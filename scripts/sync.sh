#!/bin/bash
set -u
set -o pipefail

# 接收配置文件路径与运行参数
CONFIG="${1:-repos.json}"
CACHE_FILE="${CACHE_FILE:-sync_state.json}"
FORCE_SYNC="${FORCE_SYNC:-false}"
ALLOW_NO_PAT="${ALLOW_NO_PAT:-false}"
FAIL_ON_ERROR="${FAIL_ON_ERROR:-false}"
MAX_JOBS="${MAX_JOBS:-4}"
LS_REMOTE_TIMEOUT="${LS_REMOTE_TIMEOUT:-30}"
GIT_CMD_TIMEOUT="${GIT_CMD_TIMEOUT:-300}"
GITHUB_BASE_URL="${GITHUB_BASE_URL:-https://github.com}"

# 禁止 Git LFS 在 CI 中自动拉取大文件导致卡死或超配额，保持指针文件完整
export GIT_LFS_SKIP_SMUDGE=1
export GIT_TERMINAL_PROMPT=0

# 校验 MAX_JOBS 为正整数
if ! [[ "$MAX_JOBS" =~ ^[1-9][0-9]*$ ]]; then
    MAX_JOBS=4
fi

# ================= INIT =================
START_SECONDS=$SECONDS

for cmd in git jq curl; do
    if ! command -v "$cmd" &> /dev/null; then
        echo "Error: $cmd is not installed."
        exit 1
    fi
done

HAS_TIMEOUT=false
if command -v timeout &> /dev/null; then
    HAS_TIMEOUT=true
fi

if [ ! -f "$CONFIG" ] || ! jq empty "$CONFIG" 2>/dev/null; then
    echo "Error: Config file '$CONFIG' does not exist or is invalid JSON."
    exit 1
fi

if [ ! -f "$CACHE_FILE" ] || ! jq empty "$CACHE_FILE" 2>/dev/null; then
    echo "{}" > "$CACHE_FILE"
fi

ROOT_DIR=$(pwd)
WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/git-upstream-sync.XXXXXX")
RESULTS_DIR="${WORK_DIR}/results"
mkdir -p "$RESULTS_DIR"

# 缓存快照供并行 worker 只读，父进程最后统一原子写回
CACHE_SNAPSHOT="${WORK_DIR}/cache_snapshot.json"
cp "$CACHE_FILE" "$CACHE_SNAPSHOT"

WORKER_PIDS=()
cleanup() {
    if [ "${#WORKER_PIDS[@]}" -gt 0 ]; then
        local pid
        for pid in "${WORKER_PIDS[@]}"; do
            if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
                kill "$pid" 2>/dev/null || true
            fi
        done
    fi
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT INT TERM

TOTAL=0
SKIPPED=0
NOCHANGE=0
SUCCESS=0
FAILED=0
UPDATED_REPOS=""
FAILED_REPOS=""
SUMMARY_ROWS=""

# 获取东八区时间
TZ_TIME=$(TZ='Asia/Shanghai' date '+%Y-%m-%d %H:%M:%S')

# 构造 GitHub HTTPS 认证头（不把 PAT 写入 URL 或 .git/config）
GH_AUTH_B64=""
GH_AUTH_HEADER=""
if [ -n "${GH_PAT:-}" ]; then
    GH_AUTH_B64=$(printf 'x-access-token:%s' "$GH_PAT" | base64 | tr -d '\r\n')
    GH_AUTH_HEADER="Authorization: basic ${GH_AUTH_B64}"
fi

echo "🚀 Starting Sync Job at $TZ_TIME (Force Sync: $FORCE_SYNC, Max Jobs: $MAX_JOBS)"

# ================= HELPERS =================

# 转义 HTML 特殊字符
escape_html() {
    local s="$1"
    s="${s//&/&amp;}"
    s="${s//</&lt;}"
    s="${s//>/&gt;}"
    printf '%s' "$s"
}

# 脱敏日志中的敏感 token
sanitize_log() {
    local text="$1"
    if [ -n "${GH_PAT:-}" ]; then
        text="${text//${GH_PAT}/***}"
    fi
    if [ -n "${GH_AUTH_B64:-}" ]; then
        text="${text//${GH_AUTH_B64}/***}"
    fi
    printf '%s' "$text"
}

# 带超时的命令执行封装（仅作用于外部可执行文件，防止网络挂死拖垮整个任务）
run_with_timeout() {
    local secs="$1"
    shift
    if [ "$HAS_TIMEOUT" = true ] && [ "$secs" -gt 0 ]; then
        timeout -k 10 "$secs" "$@"
    else
        "$@"
    fi
}

# 仅对 github.com 附加认证头，启用协议 v2、低速中断保护、禁用仓库 hooks 与可选超时
git_github_timeout() {
    local secs="$1"
    shift
    local common_opts=(
        -c "protocol.version=2"
        -c "http.lowSpeedLimit=1000"
        -c "http.lowSpeedTime=60"
        -c "core.hooksPath=/dev/null"
    )
    if [ -n "$GH_AUTH_HEADER" ]; then
        run_with_timeout "$secs" git "${common_opts[@]}" -c "http.https://github.com/.extraheader=${GH_AUTH_HEADER}" "$@"
    else
        run_with_timeout "$secs" git "${common_opts[@]}" "$@"
    fi
}

git_github() {
    git_github_timeout 0 "$@"
}

# 针对瞬时网络故障的带超时指数退避重试（永久性错误立即返回）
retry_git() {
    local max_attempts="$1"
    local delay="$2"
    local cmd_timeout="$3"
    local log_file="$4"
    local tmp_out="$5"
    shift 5

    local attempt=1
    local rc=0
    while [ "$attempt" -le "$max_attempts" ]; do
        : > "$tmp_out"
        rc=0
        if git_github_timeout "$cmd_timeout" "$@" > "$tmp_out" 2>&1; then
            cat "$tmp_out" >> "$log_file"
            return 0
        else
            rc=$?
        fi
        cat "$tmp_out" >> "$log_file"

        # 命中明确的非瞬时错误，不再重试
        if grep -Eqi "workflow|stale info|protected branch|Authentication failed|Repository not found|Permission to .* denied|Could not find remote branch|src refspec .* does not match|non-fast-forward" "$tmp_out"; then
            return "$rc"
        fi

        if [ "$attempt" -lt "$max_attempts" ]; then
            echo "⚠️ Git command failed (exit=${rc}, attempt ${attempt}/${max_attempts}), retrying in ${delay}s..." >> "$log_file"
            sleep "$delay"
            delay=$((delay * 2))
        fi
        attempt=$((attempt + 1))
    done
    return "$rc"
}

# 发送单段 Telegram 消息（优先 HTML，带纯文本降级与超时重试）
send_telegram_chunk() {
    local text="$1"
    local mode="${2:-HTML}"
    local response fallback_resp

    response=$(curl -sS --connect-timeout 15 --max-time 30 --retry 2 --retry-delay 2 \
        -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" \
        -d chat_id="${TG_CHAT_ID}" \
        -d parse_mode="${mode}" \
        --data-urlencode "text=${text}" 2>&1 || true)

    if echo "$response" | grep -q '"ok":true'; then
        echo "✅ Telegram notification sent successfully."
    else
        echo "⚠️ Telegram notification failed in ${mode} mode: $response"
        echo "🔄 Retrying in plain text mode..."
        fallback_resp=$(curl -sS --connect-timeout 15 --max-time 30 --retry 2 --retry-delay 2 \
            -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" \
            -d chat_id="${TG_CHAT_ID}" \
            --data-urlencode "text=${text}" 2>&1 || true)
        if echo "$fallback_resp" | grep -q '"ok":true'; then
            echo "✅ Telegram notification delivered via plain text fallback."
        else
            echo "❌ Telegram plain text fallback failed: $fallback_resp"
        fi
    fi
}

# Telegram 消息发送（自动按 3800 字符分段，避免超过 4096 上限被拒）
send_telegram() {
    local text="$1"
    local mode="${2:-HTML}"
    local max_len=3800

    if [ -z "${TG_BOT_TOKEN:-}" ] || [ -z "${TG_CHAT_ID:-}" ]; then
        echo "⚠️ TG_BOT_TOKEN or TG_CHAT_ID is not set. Skipping Telegram notification."
        return 0
    fi

    if [ "${#text}" -le "$max_len" ]; then
        send_telegram_chunk "$text" "$mode"
        return 0
    fi

    local chunk="" line
    while IFS= read -r line || [ -n "$line" ]; do
        if [ $((${#chunk} + ${#line} + 1)) -gt "$max_len" ] && [ -n "$chunk" ]; then
            send_telegram_chunk "$chunk" "$mode"
            chunk=""
        fi
        if [ "${#line}" -gt "$max_len" ]; then
            line="${line:0:$((max_len - 16))}...(truncated)"
        fi
        if [ -n "$chunk" ]; then
            chunk+=$'\n'"$line"
        else
            chunk="$line"
        fi
    done <<< "$text"

    if [ -n "$chunk" ]; then
        send_telegram_chunk "$chunk" "$mode"
    fi
}

# 获取远程指定分支最新 SHA（优先 git ls-remote 零 API 限额，可选降级 GitHub REST API）
fetch_remote_sha() {
    local repo="$1"
    local ref_branch="$2"
    local allow_api_fallback="${3:-true}"
    local sha="" attempt=1 delay=2 ls_out=""

    while [ "$attempt" -le 3 ]; do
        ls_out=$(git_github_timeout "$LS_REMOTE_TIMEOUT" ls-remote "${GITHUB_BASE_URL}/${repo}.git" "refs/heads/${ref_branch}" 2>/dev/null || true)
        sha=$(printf '%s\n' "$ls_out" | awk 'NR==1 {print $1}')
        if [[ "$sha" =~ ^[0-9a-f]{40}$ ]]; then
            printf '%s' "$sha"
            return 0
        fi
        # 若命令成功但无输出，说明分支确实不存在，直接返回
        if [ -z "$ls_out" ] && git_github_timeout "$LS_REMOTE_TIMEOUT" ls-remote --exit-code "${GITHUB_BASE_URL}/${repo}.git" HEAD >/dev/null 2>&1; then
            return 2
        fi
        [ "$attempt" -lt 3 ] && sleep "$delay" && delay=$((delay * 2))
        attempt=$((attempt + 1))
    done

    if [ "$allow_api_fallback" != "true" ]; then
        return 1
    fi

    local api_url="https://api.github.com/repos/${repo}/commits/${ref_branch}"
    local resp=""
    if [ -n "${GH_PAT:-}" ]; then
        resp=$(curl -sS --connect-timeout 15 --max-time 30 --retry 2 --retry-delay 2 \
            -H "Authorization: token ${GH_PAT}" \
            -H "Accept: application/vnd.github+json" \
            "$api_url" 2>/dev/null || true)
    else
        resp=$(curl -sS --connect-timeout 15 --max-time 30 --retry 2 --retry-delay 2 \
            -H "Accept: application/vnd.github+json" \
            "$api_url" 2>/dev/null || true)
    fi

    sha=$(printf '%s' "$resp" | jq -r '.sha // empty' 2>/dev/null || true)
    if [[ "$sha" =~ ^[0-9a-f]{40}$ ]]; then
        printf '%s' "$sha"
        return 0
    fi

    return 1
}

# 判定是否为自动同步生成的 bot 提交
is_bot_commit() {
    local commit="$1"
    local an ae msg
    an=$(git log -1 --format="%an" "$commit" 2>/dev/null || echo "")
    ae=$(git log -1 --format="%ae" "$commit" 2>/dev/null || echo "")
    msg=$(git log -1 --format="%s" "$commit" 2>/dev/null || echo "")

    if [[ "$an" == *"github-actions[bot]"* ]] || \
       [[ "$ae" == *"github-actions[bot]"* ]] || \
       [[ "$ae" == *"action@github.com"* ]] || \
       [[ "$msg" =~ ^Merge\ remote-tracking\ branch\ \'upstream/ ]] || \
       [[ "$msg" =~ ^chore\(sync\) ]]; then
        return 0
    fi
    return 1
}

# 计算确定性同步提交时间：取 base 与 upstream 中较晚者，保证同输入产生完全同一 commit SHA 且时间单调递增
compute_sync_timestamp() {
    local base_ref="$1"
    local upstream_ref="$2"
    local base_ts up_ts
    base_ts=$(git show -s --format='%ct' "$base_ref" 2>/dev/null || echo 0)
    up_ts=$(git show -s --format='%ct' "$upstream_ref" 2>/dev/null || echo 0)
    if [ "${up_ts:-0}" -ge "${base_ts:-0}" ]; then
        git show -s --format='%cI' "$upstream_ref" 2>/dev/null
    else
        git show -s --format='%cI' "$base_ref" 2>/dev/null
    fi
}

# 基于 index stage（stage 2=ours, stage 3=theirs）精确解决所有未合并冲突
# 兼容 UU/AA/AU/UA/DU/UD/DD、重命名删除冲突、文件/目录冲突、子模块及含空格/中文路径
RESOLVED_CONFLICT_COUNT=0
resolve_unmerged() {
    local pref="$1"      # ours 或 theirs
    local log_file="$2"
    RESOLVED_CONFLICT_COUNT=0

    declare -A unmerged_paths=()
    declare -A stage2_sha=() stage2_mode=()
    declare -A stage3_sha=() stage3_mode=()

    local entry meta filepath mode sha stage
    while IFS= read -r -d '' entry; do
        meta="${entry%%$'\t'*}"
        filepath="${entry#*$'\t'}"
        read -r mode sha stage <<< "$meta"
        unmerged_paths["$filepath"]=1
        if [ "$stage" = "2" ]; then
            stage2_sha["$filepath"]="$sha"
            stage2_mode["$filepath"]="$mode"
        elif [ "$stage" = "3" ]; then
            stage3_sha["$filepath"]="$sha"
            stage3_mode["$filepath"]="$mode"
        fi
    done < <(git -c core.quotepath=false ls-files -u -z 2>/dev/null)

    local target_sha target_mode checkout_flag
    for filepath in "${!unmerged_paths[@]}"; do
        RESOLVED_CONFLICT_COUNT=$((RESOLVED_CONFLICT_COUNT + 1))
        if [ "$pref" = "theirs" ]; then
            target_sha="${stage3_sha["$filepath"]:-}"
            target_mode="${stage3_mode["$filepath"]:-}"
            checkout_flag="--theirs"
        else
            target_sha="${stage2_sha["$filepath"]:-}"
            target_mode="${stage2_mode["$filepath"]:-}"
            checkout_flag="--ours"
        fi

        if [ -n "$target_sha" ]; then
            echo "   [conflict -> ${pref}] keeping ${filepath}" >> "$log_file"
            if [ "$target_mode" = "160000" ]; then
                git update-index --cacheinfo "160000,${target_sha},${filepath}" >> "$log_file" 2>&1 || return 1
            else
                if ! git_github checkout "$checkout_flag" -- "$filepath" >> "$log_file" 2>&1; then
                    rm -rf -- "$filepath"
                    git_github checkout "$checkout_flag" -- "$filepath" >> "$log_file" 2>&1 || return 1
                fi
                git add -- "$filepath" >> "$log_file" 2>&1 || return 1
            fi
        else
            echo "   [conflict -> ${pref}] keeping deletion: ${filepath}" >> "$log_file"
            git rm -f --ignore-unmatch -- "$filepath" >> "$log_file" 2>&1 || return 1
            if [ -e "$filepath" ] || [ -L "$filepath" ]; then
                rm -rf -- "$filepath"
            fi
        fi
    done

    return 0
}

# 智能合并 upstream/$upstream_branch 到当前 HEAD（BASE_COMMIT）
# 1. 先尝试无冲突干净合并（ort）
# 2. 若有冲突，回退并使用 ort -X <pref> 自动合并非冲突改动
# 3. 若仍存在结构性冲突，按 index stage 精确以 <pref> 解决
# 使用确定性时间戳提交，保证同 (BASE_COMMIT, UPSTREAM_SHA) 维持同一 commit SHA
MERGE_RESULT_DETAIL=""
smart_merge_upstream() {
    local upstream_branch="$1"
    local pref="$2"        # ours 或 theirs
    local log_file="$3"
    local upstream_ref="upstream/${upstream_branch}"
    local up_short sync_ts merge_msg

    MERGE_RESULT_DETAIL="clean merge"
    up_short=$(git rev-parse --short "$upstream_ref")
    sync_ts=$(compute_sync_timestamp "HEAD" "$upstream_ref")
    merge_msg="chore(sync): sync upstream ${upstream_branch} (${up_short})"

    local unrelated_flag=()
    if ! git merge-base HEAD "$upstream_ref" &>/dev/null; then
        unrelated_flag=(--allow-unrelated-histories)
        echo "ℹ️ Unrelated histories detected, enabling --allow-unrelated-histories." >> "$log_file"
    fi

    # 1. 尝试干净合并
    if GIT_AUTHOR_DATE="$sync_ts" GIT_COMMITTER_DATE="$sync_ts" \
       git_github merge -s ort --no-edit "${unrelated_flag[@]}" -m "$merge_msg" "$upstream_ref" >> "$log_file" 2>&1; then
        echo "✅ Clean merge succeeded without conflicts." >> "$log_file"
        return 0
    fi

    if [ -f .git/MERGE_HEAD ]; then
        git merge --abort >> "$log_file" 2>&1 || return 1
    fi

    echo "⚠️ Conflicts detected during clean merge. Retrying with ort -X ${pref}..." >> "$log_file"
    MERGE_RESULT_DETAIL="merged (${pref})"

    # 2. 尝试 hunk 级智能合并（上游非冲突修改仍正常合入）
    if ! GIT_AUTHOR_DATE="$sync_ts" GIT_COMMITTER_DATE="$sync_ts" \
         git_github merge -s ort -X "$pref" --no-edit "${unrelated_flag[@]}" \
         -m "${merge_msg} [resolved: ${pref}]" "$upstream_ref" >> "$log_file" 2>&1; then
        # 3. 精确处理残留的结构性冲突
        if [ -n "$(git ls-files -u 2>/dev/null)" ]; then
            echo "⚠️ Structural conflicts detected, resolving per-file with ${pref}..." >> "$log_file"
            if ! resolve_unmerged "$pref" "$log_file"; then
                return 1
            fi
            MERGE_RESULT_DETAIL="merged (${pref}, ${RESOLVED_CONFLICT_COUNT} structural)"
        fi

        if [ -n "$(git ls-files -u 2>/dev/null)" ]; then
            echo "❌ Unmerged entries remain after conflict resolution." >> "$log_file"
            return 1
        fi

        if [ -f .git/MERGE_HEAD ]; then
            GIT_AUTHOR_DATE="$sync_ts" GIT_COMMITTER_DATE="$sync_ts" \
            git commit --no-edit -m "${merge_msg} [resolved: ${pref}]" >> "$log_file" 2>&1 || return 1
        fi
    fi

    # 最终一致性校验：无 MERGE_HEAD、无未合并索引、工作区干净
    if [ -f .git/MERGE_HEAD ] || [ -n "$(git ls-files -u 2>/dev/null)" ] || [ -n "$(git status --porcelain 2>/dev/null)" ]; then
        return 1
    fi

    return 0
}

# 安全推送分支：快进时普通 push，重写历史时使用显式 refspec 的 --force-with-lease
safe_push() {
    local remote_url="$1"
    local src_ref="$2"
    local branch="$3"
    local origin_head="$4"
    local log_file="$5"
    local tmp_out="$6"

    if [ -z "$origin_head" ]; then
        retry_git 3 2 "$GIT_CMD_TIMEOUT" "$log_file" "$tmp_out" \
            push "$remote_url" "${src_ref}:refs/heads/${branch}"
    elif git merge-base --is-ancestor "$origin_head" "$src_ref" 2>/dev/null; then
        retry_git 3 2 "$GIT_CMD_TIMEOUT" "$log_file" "$tmp_out" \
            push "$remote_url" "${src_ref}:refs/heads/${branch}"
    else
        retry_git 3 2 "$GIT_CMD_TIMEOUT" "$log_file" "$tmp_out" \
            push "--force-with-lease=refs/heads/${branch}:${origin_head}" "$remote_url" "${src_ref}:refs/heads/${branch}"
    fi
}

# 差量同步上游 tags（仅拉取并推送 fork 缺失的 tag，不覆盖已有 tag）
sync_missing_tags() {
    local upstream_url="$1"
    local fork_url="$2"
    local log_file="$3"
    local tmp_out="$4"
    local up_tags_file="${tmp_out}.up_tags"
    local fk_tags_file="${tmp_out}.fk_tags"
    local missing_tags=()

    git_github_timeout "$LS_REMOTE_TIMEOUT" ls-remote --tags --refs "$upstream_url" 2>/dev/null \
        | awk '{sub("refs/tags/", "", $2); print $2}' | sort -u > "$up_tags_file" || return 0
    git_github_timeout "$LS_REMOTE_TIMEOUT" ls-remote --tags --refs "$fork_url" 2>/dev/null \
        | awk '{sub("refs/tags/", "", $2); print $2}' | sort -u > "$fk_tags_file" || return 0

    local tag
    while IFS= read -r tag; do
        [ -n "$tag" ] && missing_tags+=("refs/tags/${tag}:refs/tags/${tag}")
    done < <(comm -23 "$up_tags_file" "$fk_tags_file")

    if [ "${#missing_tags[@]}" -eq 0 ]; then
        return 0
    fi

    echo "🏷️  Syncing ${#missing_tags[@]} missing upstream tag(s)..." >> "$log_file"
    if git rev-parse --git-dir >/dev/null 2>&1; then
        if retry_git 2 2 "$GIT_CMD_TIMEOUT" "$log_file" "$tmp_out" fetch --no-tags "$upstream_url" "${missing_tags[@]}"; then
            retry_git 2 2 "$GIT_CMD_TIMEOUT" "$log_file" "$tmp_out" push "$fork_url" "${missing_tags[@]}" || \
                echo "⚠️ Some tags could not be pushed." >> "$log_file"
        fi
    else
        local tag_repo="${tmp_out}.tag_repo"
        rm -rf "$tag_repo"
        git init --bare -q "$tag_repo" >> "$log_file" 2>&1
        (
            cd "$tag_repo" || exit 1
            if retry_git 2 2 "$GIT_CMD_TIMEOUT" "$log_file" "$tmp_out" fetch --no-tags "$upstream_url" "${missing_tags[@]}"; then
                retry_git 2 2 "$GIT_CMD_TIMEOUT" "$log_file" "$tmp_out" push "$fork_url" "${missing_tags[@]}" || \
                    echo "⚠️ Some tags could not be pushed." >> "$log_file"
            fi
        )
        rm -rf "$tag_repo"
    fi
}

# 提取常见失败原因的可操作提示
diagnose_error() {
    local log_file="$1"
    if [ ! -f "$log_file" ]; then
        return 0
    fi
    if grep -qi "without \`workflow' scope\|without 'workflow' scope" "$log_file"; then
        echo "Hint: GH_PAT lacks 'workflow' scope required to update .github/workflows/."
    elif grep -qi "stale info" "$log_file"; then
        echo "Hint: Remote branch changed concurrently during sync; will retry on next run."
    elif grep -qi "protected branch" "$log_file"; then
        echo "Hint: Target branch has branch protection rules blocking force push."
    elif grep -qi "Authentication failed\|Permission to .* denied" "$log_file"; then
        echo "Hint: Check GH_PAT validity and write permissions for the fork."
    elif grep -qi "exit=124\|Operation timed out\|speed limit" "$log_file"; then
        echo "Hint: Git network operation timed out; check repository size or network connectivity."
    fi
}

# 写入结构化任务结果（由父进程统一汇总）
write_job_result() {
    local result_file="$1"
    local idx="$2"
    local fork="$3"
    local upstream="$4"
    local branch="$5"
    local upstream_branch="$6"
    local strategy="$7"
    local notify="$8"
    local status="$9"
    local detail="${10}"
    local cache_key="${11}"
    local upstream_sha="${12}"
    local hint="${13}"
    local error_tail="${14}"

    jq -n \
        --argjson index "$idx" \
        --arg fork "$fork" \
        --arg upstream "$upstream" \
        --arg branch "$branch" \
        --arg upstream_branch "$upstream_branch" \
        --arg strategy "$strategy" \
        --arg notify "$notify" \
        --arg status "$status" \
        --arg detail "$detail" \
        --arg cache_key "$cache_key" \
        --arg upstream_sha "$upstream_sha" \
        --arg hint "$hint" \
        --arg error_tail "$error_tail" \
        '{
            index: $index,
            fork: $fork,
            upstream: $upstream,
            branch: $branch,
            upstream_branch: $upstream_branch,
            strategy: $strategy,
            notify: $notify,
            status: $status,
            detail: $detail,
            cache_key: $cache_key,
            upstream_sha: $upstream_sha,
            hint: $hint,
            error_tail: $error_tail
        }' > "${result_file}.tmp" && mv "${result_file}.tmp" "$result_file"
}

# 单个仓库同步 Worker（运行在独立目录，安全并行）
process_repo_job() {
    local idx="$1"
    local row="$2"
    local job_dir="${WORK_DIR}/job_${idx}"
    local repo_dir="${job_dir}/repo"
    local log_file="${job_dir}/sync_error.log"
    local out_file="${job_dir}/output.log"
    local tmp_out="${job_dir}/git_cmd.out"
    local result_file="${RESULTS_DIR}/${idx}.json"

    mkdir -p "$job_dir"
    : > "$log_file"
    : > "$out_file"

    local fork upstream branch upstream_branch notify enabled strategy sync_tags cache_key
    fork=$(printf '%s' "$row" | jq -r '.fork // empty')
    upstream=$(printf '%s' "$row" | jq -r '.upstream // empty')
    branch=$(printf '%s' "$row" | jq -r '.branch // empty')
    upstream_branch=$(printf '%s' "$row" | jq -r '.upstream_branch // .branch // empty')
    notify=$(printf '%s' "$row" | jq -r 'if .notify == null then "true" else (.notify | tostring) end')
    enabled=$(printf '%s' "$row" | jq -r 'if .enabled == null then "true" else (.enabled | tostring) end')
    strategy=$(printf '%s' "$row" | jq -r '.strategy // "smart"')
    sync_tags=$(printf '%s' "$row" | jq -r 'if .sync_tags == null then "false" else (.sync_tags | tostring) end')
    cache_key="${fork}:${branch}"

    {
        echo "------------------------------------------------"
        if [ -z "$fork" ] || [ -z "$upstream" ] || [ -z "$branch" ]; then
            echo "❌ Invalid repo config entry: $row"
            write_job_result "$result_file" "$idx" "${fork:-unknown}" "${upstream:-unknown}" "${branch:-unknown}" "${upstream_branch:-unknown}" "$strategy" "$notify" \
                "fail" "invalid config" "$cache_key" "" "Missing fork, upstream, or branch in repos.json" "Invalid config: $row"
            return 0
        fi

        case "$strategy" in
            smart|theirs|smart-theirs|rebase|reset) ;;
            *)
                echo "⚠️ Unknown strategy '$strategy' for $fork, falling back to 'smart'."
                strategy="smart"
                ;;
        esac

        if [ "$enabled" != "true" ]; then
            echo "⏭️  Skipping disabled repo: $fork ($branch)"
            write_job_result "$result_file" "$idx" "$fork" "$upstream" "$branch" "$upstream_branch" "$strategy" "$notify" \
                "disabled" "disabled" "$cache_key" "" "" ""
            return 0
        fi

        echo "🔍 Checking $fork ($branch <- ${upstream}:${upstream_branch}, strategy: ${strategy})..."

        # [STEP 1] 获取 Upstream 最新 SHA（零 API 配额 ls-remote 优先）
        local upstream_sha=""
        if ! upstream_sha=$(fetch_remote_sha "$upstream" "$upstream_branch" "true"); then
            echo "⚠️ Failed to fetch upstream SHA for $upstream ($upstream_branch). Skipping."
            write_job_result "$result_file" "$idx" "$fork" "$upstream" "$branch" "$upstream_branch" "$strategy" "$notify" \
                "fail" "upstream lookup failed" "$cache_key" "" "Verify upstream repository and branch exist." "Failed to fetch upstream SHA for ${upstream}:${upstream_branch}"
            return 0
        fi

        # [STEP 2] 本地缓存对比
        local last_synced_sha
        last_synced_sha=$(jq -r --arg key "$cache_key" '.[$key] // "none"' "$CACHE_SNAPSHOT")

        echo "   Upstream Latest: ${upstream_sha:0:7}"
        echo "   Last Synced:     ${last_synced_sha:0:7}"

        if [ "$FORCE_SYNC" != "true" ] && [ "$upstream_sha" == "$last_synced_sha" ]; then
            echo "✅ No changes (Cache Hit). Skipping."
            write_job_result "$result_file" "$idx" "$fork" "$upstream" "$branch" "$upstream_branch" "$strategy" "$notify" \
                "cache_hit" "cache hit (${upstream_sha:0:7})" "$cache_key" "$upstream_sha" "" ""
            return 0
        fi

        # [STEP 3] 克隆前快速探测 Fork 远端 SHA：若已完全一致则直接零下载跳过
        local fork_sha="" fork_lookup_rc=0
        if fork_sha=$(fetch_remote_sha "$fork" "$branch" "false"); then
            fork_lookup_rc=0
        else
            fork_lookup_rc=$?
            fork_sha=""
        fi

        if [ -n "$fork_sha" ] && [ "$fork_sha" == "$upstream_sha" ]; then
            if [ "$sync_tags" == "true" ]; then
                sync_missing_tags "${GITHUB_BASE_URL}/${upstream}.git" "${GITHUB_BASE_URL}/${fork}.git" "$log_file" "$tmp_out"
            fi
            echo "✅ Already aligned with upstream (${upstream_sha:0:7}, verified via ls-remote). Skipping clone."
            write_job_result "$result_file" "$idx" "$fork" "$upstream" "$branch" "$upstream_branch" "$strategy" "$notify" \
                "skipped_push" "already aligned (${upstream_sha:0:7})" "$cache_key" "$upstream_sha" "" ""
            return 0
        fi

        echo "⚡ Syncing $fork ($branch)..."

        local sync_status="success"
        local sync_detail=""
        local fork_url="${GITHUB_BASE_URL}/${fork}.git"
        local upstream_url="${GITHUB_BASE_URL}/${upstream}.git"

        if [ -z "${GH_PAT:-}" ] && [ "$ALLOW_NO_PAT" != "true" ]; then
            echo "❌ GH_PAT is not set. Cannot clone or push $fork." | tee -a "$log_file"
            sync_status="fail"
        elif [ "$fork_lookup_rc" -eq 2 ]; then
            # Fork 仓库存在但目标分支尚不存在：自动初始化并从 upstream 创建该分支
            echo "🌱 Branch '$branch' does not exist on $fork yet. Bootstrapping from upstream/${upstream_branch}..."
            mkdir -p "$repo_dir"
            (
                cd "$repo_dir" || exit 1
                git init -q -b "$branch" >> "$log_file" 2>&1
                git config gc.auto 0
                git remote add upstream "$upstream_url"
                if ! retry_git 3 2 "$GIT_CMD_TIMEOUT" "$log_file" "$tmp_out" \
                    fetch --no-tags upstream "${upstream_branch}:refs/remotes/upstream/${upstream_branch}"; then
                    exit 1
                fi
                local fetched_sha
                fetched_sha=$(git rev-parse "upstream/${upstream_branch}")
                if ! safe_push "$fork_url" "refs/remotes/upstream/${upstream_branch}" "$branch" "" "$log_file" "$tmp_out"; then
                    exit 1
                fi
                printf '%s' "$fetched_sha" > "${job_dir}/new_upstream_sha"
            )
            if [ $? -eq 0 ] && [ -f "${job_dir}/new_upstream_sha" ]; then
                upstream_sha=$(cat "${job_dir}/new_upstream_sha")
                sync_detail="created → ${upstream_sha:0:7}"
                echo "✅ Bootstrapped branch '$branch' at ${upstream_sha:0:7}."
                if [ "$sync_tags" == "true" ]; then
                    sync_missing_tags "$upstream_url" "$fork_url" "$log_file" "$tmp_out"
                fi
            else
                echo "❌ Failed to bootstrap branch '$branch' on $fork!"
                sync_status="fail"
            fi
        else
            # 优先 blobless + no-checkout 极速克隆（完整提交图、零无关历史 blob；不支持时自动降级普通 no-checkout 克隆）
            local cloned=false
            if retry_git 2 2 "$GIT_CMD_TIMEOUT" "$log_file" "$tmp_out" \
                clone --filter=blob:none --no-checkout --no-tags --single-branch --branch "$branch" "$fork_url" "$repo_dir"; then
                cloned=true
            else
                rm -rf "$repo_dir"
                if ! grep -Eqi "Authentication failed|Repository not found|Permission to .* denied|Could not find remote branch" "$log_file"; then
                    echo "⚠️ Partial clone unavailable, retrying standard no-checkout clone..." >> "$log_file"
                    if retry_git 2 2 "$GIT_CMD_TIMEOUT" "$log_file" "$tmp_out" \
                        clone --no-checkout --no-tags --single-branch --branch "$branch" "$fork_url" "$repo_dir"; then
                        cloned=true
                    fi
                fi
            fi

            if [ "$cloned" != "true" ]; then
                echo "❌ Git clone failed for $fork!"
                sync_status="fail"
            else
                cd "$repo_dir" || return 1

                # 加固仓库本地配置，避免跨平台换行符、重命名截断与后台 GC 干扰
                git config user.name  "github-actions[bot]"
                git config user.email "github-actions[bot]@users.noreply.github.com"
                git config core.autocrlf false
                git config core.longpaths true
                git config gc.auto 0
                git config merge.renamelimit 10000

                git remote add upstream "$upstream_url"

                echo "⬇️  Fetching ONLY upstream/${upstream_branch}..."
                if ! retry_git 3 2 "$GIT_CMD_TIMEOUT" "$log_file" "$tmp_out" \
                    fetch --no-tags upstream "${upstream_branch}:refs/remotes/upstream/${upstream_branch}"; then
                    echo "❌ Git fetch upstream failed!"
                    sync_status="fail"
                else
                    local origin_head_sha upstream_fetch_sha
                    origin_head_sha=$(git rev-parse "refs/remotes/origin/${branch}")
                    upstream_fetch_sha=$(git rev-parse "refs/remotes/upstream/${upstream_branch}")
                    upstream_sha="$upstream_fetch_sha"

                    if [ "$origin_head_sha" == "$upstream_fetch_sha" ]; then
                        echo "✅ Already aligned with upstream (${upstream_fetch_sha:0:7}). No changes needed."
                        sync_status="skipped_push"
                        sync_detail="already aligned (${upstream_fetch_sha:0:7})"
                    elif [ "$strategy" == "reset" ]; then
                        echo "🔄 Strategy=reset: aligning directly with upstream (${upstream_fetch_sha:0:7})..."
                        if ! safe_push "$fork_url" "refs/remotes/upstream/${upstream_branch}" "$branch" "$origin_head_sha" "$log_file" "$tmp_out"; then
                            echo "❌ Push failed!"
                            sync_status="fail"
                        else
                            sync_detail="reset → ${upstream_fetch_sha:0:7}"
                            echo "✅ Successfully reset to upstream (${upstream_fetch_sha:0:7})."
                        fi
                    else
                        # 1. 查找基础提交：仅跳过不在 upstream 历史中的旧 bot 同步提交，绝不误伤上游自身 bot 提交
                        local curr="$origin_head_sha" parent=""
                        while true; do
                            if git merge-base --is-ancestor "$curr" "$upstream_fetch_sha" 2>/dev/null; then
                                break
                            fi
                            if ! is_bot_commit "$curr"; then
                                break
                            fi
                            parent=$(git rev-parse "${curr}^1" 2>/dev/null || true)
                            if [ -z "$parent" ]; then
                                break
                            fi
                            curr="$parent"
                        done

                        local base_commit
                        base_commit=$(git rev-parse "$curr")
                        echo "   Origin Head: ${origin_head_sha:0:7}"
                        echo "   Base Commit: ${base_commit:0:7}"

                        # 2. 根据提交拓扑选择最优同步路径（纯 fork 与跳过路径零 checkout 直接推送）
                        if git merge-base --is-ancestor "$base_commit" "$upstream_fetch_sha" 2>/dev/null; then
                            echo "🧹 Pure fork detected (no custom commits). Aligning directly with upstream (no-checkout)..."
                            if ! safe_push "$fork_url" "refs/remotes/upstream/${upstream_branch}" "$branch" "$origin_head_sha" "$log_file" "$tmp_out"; then
                                echo "❌ Push failed!"
                                sync_status="fail"
                            else
                                sync_detail="aligned → ${upstream_fetch_sha:0:7}"
                                echo "✅ Successfully aligned with upstream (${upstream_fetch_sha:0:7})."
                            fi
                        elif git merge-base --is-ancestor "$upstream_fetch_sha" "$base_commit" 2>/dev/null; then
                            if [ "$origin_head_sha" == "$base_commit" ]; then
                                echo "✅ Upstream already contained in user history. Keeping commit ${origin_head_sha:0:7}."
                                sync_status="skipped_push"
                                sync_detail="up to date (${origin_head_sha:0:7})"
                            else
                                echo "🧹 Removing stale bot commits (upstream already in base history)..."
                                if ! safe_push "$fork_url" "$base_commit" "$branch" "$origin_head_sha" "$log_file" "$tmp_out"; then
                                    echo "❌ Push failed!"
                                    sync_status="fail"
                                else
                                    sync_detail="cleaned → ${base_commit:0:7}"
                                    echo "✅ Cleaned up stale bot commits."
                                fi
                            fi
                        else
                            local origin_p1 origin_p2
                            origin_p1=$(git rev-parse "${origin_head_sha}^1" 2>/dev/null || true)
                            origin_p2=$(git rev-parse "${origin_head_sha}^2" 2>/dev/null || true)

                            if [ "$strategy" != "rebase" ] && \
                               [ "$origin_head_sha" != "$base_commit" ] && \
                               is_bot_commit "$origin_head_sha" && \
                               [ "$origin_p1" == "$base_commit" ] && \
                               [ "$origin_p2" == "$upstream_fetch_sha" ]; then
                                echo "✅ Already synced (same base + upstream commit). Keeping existing commit ${origin_head_sha:0:7}."
                                sync_status="skipped_push"
                                sync_detail="same commit (${origin_head_sha:0:7})"
                            else
                                echo "🌟 User custom commits detected! Checking out base (${base_commit:0:7})..."
                                if ! git_github checkout -f -B "$branch" "$base_commit" >> "$log_file" 2>&1; then
                                    echo "❌ Checkout base commit failed!"
                                    sync_status="fail"
                                else
                                    local merge_pref="ours"
                                    if [ "$strategy" == "theirs" ] || [ "$strategy" == "smart-theirs" ]; then
                                        merge_pref="theirs"
                                    fi

                                    local rebased=false
                                    if [ "$strategy" == "rebase" ]; then
                                        local merge_base
                                        merge_base=$(git merge-base "$base_commit" "$upstream_fetch_sha" 2>/dev/null || true)
                                        if [ -n "$merge_base" ]; then
                                            echo "📐 Trying clean rebase onto upstream/${upstream_branch}..."
                                            if git_github rebase --onto "upstream/${upstream_branch}" "$merge_base" "$branch" >> "$log_file" 2>&1; then
                                                rebased=true
                                                MERGE_RESULT_DETAIL="rebased"
                                                echo "✅ Clean rebase succeeded." >> "$log_file"
                                            else
                                                echo "⚠️ Rebase encountered conflicts, aborting and falling back to smart merge..." >> "$log_file"
                                                git rebase --abort >> "$log_file" 2>&1 || true
                                                git_github checkout -f -B "$branch" "$base_commit" >> "$log_file" 2>&1 || true
                                            fi
                                        fi
                                    fi

                                    if [ "$rebased" != "true" ]; then
                                        if ! smart_merge_upstream "$upstream_branch" "$merge_pref" "$log_file"; then
                                            echo "❌ Merge failed (unresolved conflicts)!"
                                            sync_status="fail"
                                        fi
                                    fi

                                    if [ "$sync_status" = "success" ]; then
                                        local new_head_sha
                                        new_head_sha=$(git rev-parse HEAD)
                                        if [ "$new_head_sha" == "$origin_head_sha" ]; then
                                            echo "✅ Resulting commit identical (${new_head_sha:0:7}). Skipping push."
                                            sync_status="skipped_push"
                                            sync_detail="identical commit (${new_head_sha:0:7})"
                                        else
                                            echo "✅ Sync ready (${MERGE_RESULT_DETAIL} → ${new_head_sha:0:7}), pushing..."
                                            if ! safe_push "$fork_url" "HEAD" "$branch" "$origin_head_sha" "$log_file" "$tmp_out"; then
                                                echo "❌ Push failed!"
                                                sync_status="fail"
                                            else
                                                sync_detail="${MERGE_RESULT_DETAIL} → ${new_head_sha:0:7}"
                                            fi
                                        fi
                                    fi
                                fi
                            fi
                        fi
                    fi

                    # 可选：差量同步上游缺失 tags
                    if [ "$sync_tags" == "true" ] && { [ "$sync_status" = "success" ] || [ "$sync_status" = "skipped_push" ]; }; then
                        sync_missing_tags "$upstream_url" "$fork_url" "$log_file" "$tmp_out"
                    fi
                fi

                cd "$ROOT_DIR" || true
            fi
        fi

        # 即时释放临时仓库磁盘空间，避免多仓库并发占满 runner 磁盘
        rm -rf "$repo_dir"

        local hint="" error_tail=""
        if [ "$sync_status" = "fail" ]; then
            hint=$(diagnose_error "$log_file")
            if [ -f "$log_file" ]; then
                error_tail=$(sanitize_log "$(tail -n 20 "$log_file")")
            fi
        fi

        write_job_result "$result_file" "$idx" "$fork" "$upstream" "$branch" "$upstream_branch" "$strategy" "$notify" \
            "$sync_status" "$sync_detail" "$cache_key" "$upstream_sha" "$hint" "$error_tail"
    } > "$out_file" 2>&1
}

# ================= DISPATCH (BOUNDED PARALLEL) =================
ROWS=()
declare -A SEEN_KEYS=()

while IFS= read -r row; do
    [ -z "$row" ] && continue
    f=$(printf '%s' "$row" | jq -r '.fork // empty')
    b=$(printf '%s' "$row" | jq -r '.branch // empty')
    k="${f}:${b}"
    if [ -n "$f" ] && [ -n "$b" ] && [ -n "${SEEN_KEYS["$k"]:-}" ]; then
        echo "⚠️ Duplicate entry detected in $CONFIG for $k, skipping duplicate."
        continue
    fi
    [ -n "$f" ] && [ -n "$b" ] && SEEN_KEYS["$k"]=1
    ROWS+=("$row")
done < <(jq -c '.[]' "$CONFIG")

TOTAL="${#ROWS[@]}"
ACTIVE_PIDS=()

wait_for_slot() {
    while [ "${#ACTIVE_PIDS[@]}" -ge "$MAX_JOBS" ]; do
        local next_active=() pid
        for pid in "${ACTIVE_PIDS[@]}"; do
            if kill -0 "$pid" 2>/dev/null; then
                next_active+=("$pid")
            else
                wait "$pid" 2>/dev/null || true
            fi
        done
        if [ "${#next_active[@]}" -gt 0 ]; then
            ACTIVE_PIDS=("${next_active[@]}")
        else
            ACTIVE_PIDS=()
        fi
        if [ "${#ACTIVE_PIDS[@]}" -ge "$MAX_JOBS" ]; then
            sleep 0.2
        fi
    done
}

for idx in "${!ROWS[@]}"; do
    if [ "$MAX_JOBS" -eq 1 ]; then
        process_repo_job "$idx" "${ROWS[$idx]}"
    else
        wait_for_slot
        process_repo_job "$idx" "${ROWS[$idx]}" &
        pid=$!
        ACTIVE_PIDS+=("$pid")
        WORKER_PIDS+=("$pid")
    fi
done

# 等待全部并发任务完成
if [ "${#ACTIVE_PIDS[@]}" -gt 0 ]; then
    for pid in "${ACTIVE_PIDS[@]}"; do
        [ -n "$pid" ] && wait "$pid" 2>/dev/null || true
    done
fi

# ================= AGGREGATE & ATOMIC CACHE UPDATE =================
CACHE_UPDATES_FILE="${WORK_DIR}/cache_updates.jsonl"
: > "$CACHE_UPDATES_FILE"

for idx in "${!ROWS[@]}"; do
    job_out="${WORK_DIR}/job_${idx}/output.log"
    result_file="${RESULTS_DIR}/${idx}.json"

    if [ -f "$job_out" ]; then
        cat "$job_out"
    fi

    if [ ! -f "$result_file" ]; then
        # Worker 异常崩溃兜底（如 OOM）
        fallback_fork=$(printf '%s' "${ROWS[$idx]}" | jq -r '.fork // "unknown"')
        fallback_branch=$(printf '%s' "${ROWS[$idx]}" | jq -r '.branch // "unknown"')
        echo "❌ Worker for ${fallback_fork} (${fallback_branch}) exited unexpectedly without result."
        FAILED=$((FAILED + 1))
        FAILED_REPOS+="❌ $(escape_html "${fallback_fork} (${fallback_branch})") [worker crashed]"$'\n'
        SUMMARY_ROWS+="| \`${fallback_fork}\` | \`${fallback_branch}\` | ❌ Failed | - | worker crashed |"$'\n'
        continue
    fi

    fork=$(jq -r '.fork' "$result_file")
    upstream=$(jq -r '.upstream' "$result_file")
    branch=$(jq -r '.branch' "$result_file")
    upstream_branch=$(jq -r '.upstream_branch' "$result_file")
    strategy=$(jq -r '.strategy' "$result_file")
    notify=$(jq -r '.notify' "$result_file")
    status=$(jq -r '.status' "$result_file")
    detail=$(jq -r '.detail' "$result_file")
    cache_key=$(jq -r '.cache_key' "$result_file")
    upstream_sha=$(jq -r '.upstream_sha' "$result_file")
    hint=$(jq -r '.hint' "$result_file")
    error_tail=$(jq -r '.error_tail' "$result_file")

    case "$status" in
        disabled)
            SKIPPED=$((SKIPPED + 1))
            NOCHANGE=$((NOCHANGE + 1))
            SUMMARY_ROWS+="| \`${fork}\` | \`${branch}\` | ⏭️ Disabled | ${strategy} | - |"$'\n'
            ;;
        cache_hit)
            NOCHANGE=$((NOCHANGE + 1))
            SUMMARY_ROWS+="| \`${fork}\` | \`${branch}\` | ➖ Cache Hit | ${strategy} | \`${upstream_sha:0:7}\` |"$'\n'
            ;;
        skipped_push)
            NOCHANGE=$((NOCHANGE + 1))
            SUMMARY_ROWS+="| \`${fork}\` | \`${branch}\` | ➖ No Change | ${strategy} | \`${detail}\` |"$'\n'
            if [ -n "$upstream_sha" ]; then
                jq -n --arg k "$cache_key" --arg v "$upstream_sha" '{key:$k, value:$v}' >> "$CACHE_UPDATES_FILE"
            fi
            ;;
        success)
            SUCCESS=$((SUCCESS + 1))
            if [ "$notify" == "true" ]; then
                UPDATED_REPOS+="✅ $(escape_html "$fork ($branch)") [$(escape_html "$detail")]"$'\n'
            fi
            SUMMARY_ROWS+="| \`${fork}\` | \`${branch}\` | 🟢 Updated | ${strategy} | \`${detail}\` |"$'\n'
            if [ -n "$upstream_sha" ]; then
                jq -n --arg k "$cache_key" --arg v "$upstream_sha" '{key:$k, value:$v}' >> "$CACHE_UPDATES_FILE"
            fi
            ;;
        *)
            FAILED=$((FAILED + 1))
            FAILED_REPOS+="❌ $(escape_html "$fork ($branch)")"$'\n'
            SUMMARY_ROWS+="| \`${fork}\` | \`${branch}\` | ❌ Failed | ${strategy} | ${hint:-${detail:-see log}} |"$'\n'

            FAIL_MSG="❌ <b>Sync Failed</b>"$'\n'
            FAIL_MSG+="<b>Repo:</b> $(escape_html "$fork")"$'\n'
            FAIL_MSG+="<b>Branch:</b> $(escape_html "$branch")"$'\n'
            FAIL_MSG+="<b>Upstream:</b> $(escape_html "${upstream}:${upstream_branch}")"$'\n'
            if [ -n "$hint" ]; then
                FAIL_MSG+="💡 <b>Hint:</b> $(escape_html "$hint")"$'\n'
            fi
            FAIL_MSG+=$'\n'"📝 <b>Log:</b>"$'\n<pre>'$(escape_html "$error_tail")'</pre>'

            send_telegram "$FAIL_MSG" "HTML"
            ;;
    esac
done

# 一次性原子写回 sync_state.json
if [ -s "$CACHE_UPDATES_FILE" ]; then
    UPDATES_OBJ=$(jq -s 'from_entries' "$CACHE_UPDATES_FILE")
    if jq --argjson updates "$UPDATES_OBJ" '. + $updates' "$CACHE_FILE" > "${CACHE_FILE}.tmp"; then
        mv "${CACHE_FILE}.tmp" "$CACHE_FILE"
    else
        rm -f "${CACHE_FILE}.tmp"
        echo "⚠️ Failed to update $CACHE_FILE atomically."
    fi
fi

ELAPSED=$((SECONDS - START_SECONDS))
echo "------------------------------------------------"
echo "⏱️  Finished in ${ELAPSED}s (Total: ${TOTAL}, Updated: ${SUCCESS}, No Change: ${NOCHANGE}, Disabled: ${SKIPPED}, Failed: ${FAILED})"

# ================= GITHUB STEP SUMMARY =================
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
        echo "## 🔄 Git Upstream Sync Report (${TZ_TIME})"
        echo ""
        echo "- **Total:** ${TOTAL} | **Updated:** ${SUCCESS} | **No Change:** ${NOCHANGE} | **Disabled:** ${SKIPPED} | **Failed:** ${FAILED} | **Duration:** ${ELAPSED}s"
        echo ""
        echo "| Repository | Branch | Status | Strategy | Details |"
        echo "| :--- | :--- | :--- | :--- | :--- |"
        printf '%s' "$SUMMARY_ROWS"
    } >> "$GITHUB_STEP_SUMMARY"
fi

# ================= FINAL REPORT =================
if [ "$TOTAL" -eq "$NOCHANGE" ]; then
    echo "ℹ️ No changes detected across all $TOTAL repositories. No Telegram notification sent."
    exit 0
fi

if [ "$FAILED" -eq 0 ] && [ -z "$UPDATED_REPOS" ]; then
    echo "ℹ️ Updates completed (notifications suppressed by repo config)."
    exit 0
fi

REPORT="📊 <b>Github 上游同步报告</b>"$'\n'
REPORT+="🕒 <b>时间：</b>${TZ_TIME} (耗时 ${ELAPSED}s)"$'\n\n'
REPORT+="📦 <b>仓库总数：</b>${TOTAL}"$'\n'
REPORT+="➖ <b>无变化：</b>${NOCHANGE}"$'\n'
REPORT+="🟢 <b>成功更新：</b>${SUCCESS}"$'\n'
REPORT+="🔴 <b>更新失败：</b>${FAILED}"$'\n'

if [ -n "$UPDATED_REPOS" ]; then
    REPORT+=$'\n'"🚀 <b>更新列表：</b>"$'\n'"${UPDATED_REPOS}"
fi

if [ -n "$FAILED_REPOS" ]; then
    REPORT+=$'\n'"💥 <b>失败列表：</b>"$'\n'"${FAILED_REPOS}"
fi

send_telegram "$REPORT" "HTML"

echo "✅ All done."

if [ "$FAIL_ON_ERROR" == "true" ] && [ "$FAILED" -gt 0 ]; then
    exit 1
fi

#!/bin/bash
set -u

# 接收配置文件路径
CONFIG="${1:-repos.json}"
CACHE_FILE="sync_state.json"
FORCE_SYNC="${FORCE_SYNC:-false}"

# ================= INIT =================
if [ ! -f "$CACHE_FILE" ]; then
  echo "{}" > "$CACHE_FILE"
fi

TOTAL=0
NOCHANGE=0
SUCCESS=0
FAILED=0
UPDATED_REPOS=""
FAILED_REPOS=""

# 获取东八区时间
TZ_TIME=$(TZ='Asia/Shanghai' date '+%Y-%m-%d %H:%M:%S')

# 依赖检查
if ! command -v jq &> /dev/null; then
    echo "Error: jq is not installed."
    exit 1
fi

echo "🚀 Starting Sync Job at $TZ_TIME (Force Sync: $FORCE_SYNC)"

# 转义 HTML 特殊字符
escape_html() {
    local s="$1"
    s="${s//&/&amp;}"
    s="${s//</&lt;}"
    s="${s//>/&gt;}"
    printf '%s' "$s"
}

# Telegram 消息发送函数（优先 HTML，带错误捕获与纯文本降级保护）
send_telegram() {
    local text="$1"
    local mode="${2:-HTML}"
    
    if [ -z "${TG_BOT_TOKEN:-}" ] || [ -z "${TG_CHAT_ID:-}" ]; then
        echo "⚠️ TG_BOT_TOKEN or TG_CHAT_ID is not set. Skipping Telegram notification."
        return 0
    fi

    local response
    response=$(curl -s -S -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" \
        -d chat_id="${TG_CHAT_ID}" \
        -d parse_mode="${mode}" \
        --data-urlencode "text=${text}" 2>&1)

    if echo "$response" | grep -q '"ok":true'; then
        echo "✅ Telegram notification sent successfully."
    else
        echo "⚠️ Telegram notification failed in ${mode} mode: $response"
        echo "🔄 Retrying in plain text mode..."
        local fallback_resp
        fallback_resp=$(curl -s -S -X POST "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" \
            -d chat_id="${TG_CHAT_ID}" \
            --data-urlencode "text=${text}" 2>&1)
        if echo "$fallback_resp" | grep -q '"ok":true'; then
            echo "✅ Telegram notification delivered via plain text fallback."
        else
            echo "❌ Telegram plain text fallback failed: $fallback_resp"
        fi
    fi
}

# 脱敏日志中的敏感 token
sanitize_log() {
    local text="$1"
    if [ -n "${GH_PAT:-}" ]; then
        text="${text//${GH_PAT}/***}"
    fi
    printf '%s' "$text"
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

# 按文件状态精确解决未合并冲突（优先保留 ours/用户修改与删除）
resolve_unmerged_with_ours() {
    local log_file="$1"
    local entry xy filepath orig_path
    local had_conflict=0

    while IFS= read -r -d '' entry; do
        xy="${entry:0:2}"
        filepath="${entry:3}"

        # R/C 状态在 -z 模式下会紧跟一个原路径字段，需消费掉以免错位
        case "$xy" in
            R*|*R|C*|*C)
                IFS= read -r -d '' orig_path || true
                ;;
        esac

        case "$xy" in
            DD|DU)
                # 双方删除 或 我们删除/上游修改 -> 保持删除
                had_conflict=1
                echo "   [conflict $xy] keeping deletion: $filepath" >> "$log_file"
                git rm -f -- "$filepath" >> "$log_file" 2>&1 || return 1
                ;;
            UD)
                # 我们修改/上游删除 -> 保留我们的文件
                had_conflict=1
                echo "   [conflict $xy] keeping our file: $filepath" >> "$log_file"
                git add -- "$filepath" >> "$log_file" 2>&1 || return 1
                ;;
            UU|AA|AU|UA)
                # 内容冲突 / 双方新增 / 单方新增冲突 -> 取 ours 并暂存
                had_conflict=1
                echo "   [conflict $xy] keeping ours: $filepath" >> "$log_file"
                git checkout --ours -- "$filepath" >> "$log_file" 2>&1 || return 1
                git add -- "$filepath" >> "$log_file" 2>&1 || return 1
                ;;
        esac
    done < <(git -c core.quotepath=false status --porcelain -z 2>/dev/null)

    return 0
}

# 智能合并 upstream/$branch 到当前 HEAD（BASE_COMMIT）
# 1. 先尝试无冲突干净合并
# 2. 若有冲突，回退并使用 ort -X ours 自动合并非冲突改动
# 3. 若仍存在结构性冲突（DU/UD/DD/AA/AU/UA），按文件精确以 ours 解决
smart_merge_upstream() {
    local branch="$1"
    local log_file="$2"
    local merge_msg="chore(sync): sync upstream $branch"

    # 确保 merge 可以使用 --allow-unrelated-histories，仅在无共同祖先时实际触发
    local unrelated_flag=()
    if ! git merge-base HEAD "upstream/$branch" &>/dev/null; then
        unrelated_flag=(--allow-unrelated-histories)
        echo "ℹ️ Unrelated histories detected, enabling --allow-unrelated-histories." >> "$log_file"
    fi

    # 1. 尝试干净合并
    if git merge -s ort --no-edit "${unrelated_flag[@]}" -m "$merge_msg" "upstream/$branch" >> "$log_file" 2>&1; then
        echo "✅ Clean merge succeeded without conflicts." >> "$log_file"
        return 0
    fi

    # 清理失败的干净合并状态
    if [ -f .git/MERGE_HEAD ]; then
        git merge --abort >> "$log_file" 2>&1 || return 1
    fi

    echo "⚠️ Conflicts detected during clean merge. Retrying with ort -X ours..." >> "$log_file"

    # 2. 尝试 hunk 级 ours 智能合并（上游非冲突修改仍会正常合入）
    if ! git merge -s ort -X ours --no-edit "${unrelated_flag[@]}" -m "${merge_msg} (resolved with ours)" "upstream/$branch" >> "$log_file" 2>&1; then
        # 3. 精确处理残留的结构性冲突
        if [ -n "$(git ls-files -u 2>/dev/null)" ]; then
            echo "⚠️ Structural conflicts detected, resolving per-file with ours..." >> "$log_file"
            if ! resolve_unmerged_with_ours "$log_file"; then
                return 1
            fi
        fi

        if [ -n "$(git ls-files -u 2>/dev/null)" ]; then
            echo "❌ Unmerged entries remain after conflict resolution." >> "$log_file"
            return 1
        fi

        if [ -f .git/MERGE_HEAD ]; then
            git commit --no-edit -m "${merge_msg} (resolved with ours)" >> "$log_file" 2>&1 || return 1
        fi
    fi

    # 最终一致性校验：无 MERGE_HEAD、无未合并索引、工作区干净
    if [ -f .git/MERGE_HEAD ] || [ -n "$(git ls-files -u 2>/dev/null)" ] || [ -n "$(git status --porcelain 2>/dev/null)" ]; then
        return 1
    fi

    return 0
}

# 安全推送分支：快进时普通 push，重写历史时使用 --force-with-lease
safe_push() {
    local remote_url="$1"
    local branch="$2"
    local origin_head="$3"
    local log_file="$4"

    if git merge-base --is-ancestor "$origin_head" HEAD 2>/dev/null; then
        git push "$remote_url" "$branch" >> "$log_file" 2>&1
    else
        git push --force-with-lease "$remote_url" "$branch" >> "$log_file" 2>&1
    fi
}

# ================= LOOP =================
while IFS= read -r row; do
  [ -z "$row" ] && continue
  TOTAL=$((TOTAL + 1))

  # 解析 JSON 配置
  fork=$(echo "$row" | jq -r '.fork')
  upstream=$(echo "$row" | jq -r '.upstream')
  branch=$(echo "$row" | jq -r '.branch')
  notify=$(echo "$row" | jq -r '.notify')

  echo "------------------------------------------------"
  echo "🔍 Checking $fork ($branch)..."

  # [STEP 1] 获取 Upstream 特定分支的最新 SHA
  UPSTREAM_API="https://api.github.com/repos/$upstream/commits/$branch"
  if [ -n "${GH_PAT:-}" ]; then
      UPSTREAM_DATA=$(curl -s -H "Authorization: token $GH_PAT" "$UPSTREAM_API")
  else
      UPSTREAM_DATA=$(curl -s "$UPSTREAM_API")
  fi

  UPSTREAM_SHA=$(echo "$UPSTREAM_DATA" | jq -r '.sha // empty')

  # 异常处理
  if [ -z "$UPSTREAM_SHA" ] || [ "$UPSTREAM_SHA" == "null" ]; then
      echo "⚠️ Failed to fetch upstream SHA for $upstream. Skipping."
      FAILED=$((FAILED + 1))
      FAILED_REPOS+="❌ $(escape_html "$fork ($branch)")"$'\n'
      continue
  fi

  # [STEP 2] 读取本地缓存对比
  CACHE_KEY="${fork}:${branch}"
  LAST_SYNCED_SHA=$(jq -r --arg key "$CACHE_KEY" '.[$key] // "none"' "$CACHE_FILE")

  echo "   Upstream Latest: ${UPSTREAM_SHA:0:7}"
  echo "   Last Synced:     ${LAST_SYNCED_SHA:0:7}"

  # 缓存命中：若非强制同步且 SHA 相同，则跳过
  if [ "$FORCE_SYNC" != "true" ] && [ "$UPSTREAM_SHA" == "$LAST_SYNCED_SHA" ]; then
      echo "✅ No changes (Cache Hit). Skipping."
      NOCHANGE=$((NOCHANGE + 1))
      continue
  fi

  echo "⚡ Syncing $fork ($branch)..."

  # ================= SYNC PROCESS =================
  rm -rf repo
  LOG_FILE="../sync_error.log"
  rm -f "$LOG_FILE"
  SYNC_STATUS="success"

  if [ -z "${GH_PAT:-}" ]; then
      echo "❌ GH_PAT is not set. Cannot clone or push $fork." | tee -a "$LOG_FILE"
      SYNC_STATUS="fail"
  elif ! GIT_TERMINAL_PROMPT=0 git clone --single-branch --branch "$branch" "https://$GH_PAT@github.com/$fork.git" repo >> "$LOG_FILE" 2>&1; then
      echo "❌ Git clone failed for $fork!"
      SYNC_STATUS="fail"
  else
      cd repo || exit 1
      PUSH_URL="https://$GH_PAT@github.com/$fork.git"

      git config user.name  "github-actions[bot]"
      git config user.email "github-actions[bot]@users.noreply.github.com"

      git remote add upstream "https://github.com/$upstream.git"

      echo "⬇️  Fetching ONLY upstream/$branch..."
      if ! GIT_TERMINAL_PROMPT=0 git fetch --no-tags upstream "$branch:refs/remotes/upstream/$branch" >> "$LOG_FILE" 2>&1; then
          echo "❌ Git fetch upstream failed!"
          SYNC_STATUS="fail"
      else
          echo "🔀 Checking out branch $branch..."
          if ! git checkout -B "$branch" "origin/$branch" >> "$LOG_FILE" 2>&1; then
              echo "❌ Checkout failed! (Branch might not exist on origin?)"
              SYNC_STATUS="fail"
          else
              ORIGIN_HEAD_SHA=$(git rev-parse HEAD)
              UPSTREAM_FETCH_SHA=$(git rev-parse "upstream/$branch")
              UPSTREAM_SHA="$UPSTREAM_FETCH_SHA"

              # 快速路径：HEAD 已经与上游完全一致，无需任何操作
              if [ "$ORIGIN_HEAD_SHA" == "$UPSTREAM_FETCH_SHA" ]; then
                  echo "✅ Already aligned with upstream (${UPSTREAM_FETCH_SHA:0:7}). No changes needed."
                  SYNC_STATUS="skipped_push"
              else
                  # 1. 查找基础提交：仅跳过不在 upstream 历史中的旧 bot 同步提交，绝不误伤上游自身的 bot 提交
                  CURR="HEAD"
                  while true; do
                      if git merge-base --is-ancestor "$CURR" "upstream/$branch" 2>/dev/null; then
                          break
                      fi
                      if ! is_bot_commit "$CURR"; then
                          break
                      fi
                      PARENT=$(git rev-parse "${CURR}^1" 2>/dev/null || true)
                      if [ -z "$PARENT" ]; then
                          break
                      fi
                      CURR="$PARENT"
                  done

                  BASE_COMMIT=$(git rev-parse "$CURR")
                  echo "   Origin Head: ${ORIGIN_HEAD_SHA:0:7}"
                  echo "   Base Commit: ${BASE_COMMIT:0:7}"

                  # 2. 判断用户是否存在自定义提交
                  if git merge-base --is-ancestor "$BASE_COMMIT" "upstream/$branch" 2>/dev/null; then
                      # 纯 fork（无自定义提交）：直接对齐到 upstream 同一 commit
                      echo "🧹 Pure fork detected (no custom commits). Aligning directly with upstream..."
                      git reset --hard "upstream/$branch" >> "$LOG_FILE" 2>&1
                      if ! GIT_TERMINAL_PROMPT=0 safe_push "$PUSH_URL" "$branch" "$ORIGIN_HEAD_SHA" "$LOG_FILE"; then
                          echo "❌ Push failed!"
                          SYNC_STATUS="fail"
                      else
                          echo "✅ Successfully aligned with upstream (${UPSTREAM_FETCH_SHA:0:7})."
                      fi
                  elif git merge-base --is-ancestor "upstream/$branch" "$BASE_COMMIT" 2>/dev/null; then
                      # 上游已完全包含在用户自定义提交历史中，无需额外 merge commit
                      if [ "$ORIGIN_HEAD_SHA" == "$BASE_COMMIT" ]; then
                          echo "✅ Upstream already contained in user history. Keeping commit ${ORIGIN_HEAD_SHA:0:7}."
                          SYNC_STATUS="skipped_push"
                      else
                          echo "🧹 Removing stale bot commits (upstream already in base history)..."
                          git reset --hard "$BASE_COMMIT" >> "$LOG_FILE" 2>&1
                          if ! GIT_TERMINAL_PROMPT=0 safe_push "$PUSH_URL" "$branch" "$ORIGIN_HEAD_SHA" "$LOG_FILE"; then
                              echo "❌ Push failed!"
                              SYNC_STATUS="fail"
                          else
                              echo "✅ Cleaned up stale bot commits."
                          fi
                      fi
                  else
                      # 用户存在自定义提交：检查当前 HEAD 是否已是对 (BASE_COMMIT, UPSTREAM_FETCH_SHA) 的唯一同步提交
                      ORIGIN_P1=$(git rev-parse "${ORIGIN_HEAD_SHA}^1" 2>/dev/null || true)
                      ORIGIN_P2=$(git rev-parse "${ORIGIN_HEAD_SHA}^2" 2>/dev/null || true)

                      if [ "$ORIGIN_HEAD_SHA" != "$BASE_COMMIT" ] && \
                         is_bot_commit "$ORIGIN_HEAD_SHA" && \
                         [ "$ORIGIN_P1" == "$BASE_COMMIT" ] && \
                         [ "$ORIGIN_P2" == "$UPSTREAM_FETCH_SHA" ]; then
                          echo "✅ Already synced (same base + upstream commit). Keeping existing commit ${ORIGIN_HEAD_SHA:0:7}."
                          SYNC_STATUS="skipped_push"
                      else
                          echo "🌟 User custom commits detected! Resetting to base (${BASE_COMMIT:0:7}) and smart-merging upstream..."
                          git reset --hard "$BASE_COMMIT" >> "$LOG_FILE" 2>&1

                          if ! smart_merge_upstream "$branch" "$LOG_FILE"; then
                              echo "❌ Merge failed (unresolved conflicts)!"
                              SYNC_STATUS="fail"
                          else
                              echo "✅ Smart merge success, pushing (keeping user commits + single sync commit)..."
                              if ! GIT_TERMINAL_PROMPT=0 safe_push "$PUSH_URL" "$branch" "$ORIGIN_HEAD_SHA" "$LOG_FILE"; then
                                  echo "❌ Push failed!"
                                  SYNC_STATUS="fail"
                              fi
                          fi
                      fi
                  fi
              fi
          fi
      fi

      cd ..
      rm -rf repo
  fi

  # ================= UPDATE CACHE & REPORT =================
  if [ "$SYNC_STATUS" = "success" ] || [ "$SYNC_STATUS" = "skipped_push" ]; then
      if [ "$SYNC_STATUS" = "success" ]; then
          SUCCESS=$((SUCCESS + 1))
          UPDATED_REPOS+="✅ $(escape_html "$fork ($branch)")"$'\n'
      else
          NOCHANGE=$((NOCHANGE + 1))
      fi

      jq --arg key "$CACHE_KEY" --arg sha "$UPSTREAM_SHA" '.[$key] = $sha' "$CACHE_FILE" > "${CACHE_FILE}.tmp" && mv "${CACHE_FILE}.tmp" "$CACHE_FILE"
  else
      FAILED=$((FAILED + 1))
      FAILED_REPOS+="❌ $(escape_html "$fork ($branch)")"$'\n'

      ERROR_LOG=""
      if [ -f "$LOG_FILE" ]; then
          ERROR_LOG=$(sanitize_log "$(tail -n 15 "$LOG_FILE")")
      fi

      FAIL_MSG="❌ <b>Sync Failed</b>"$'\n'
      FAIL_MSG+="<b>Repo:</b> $(escape_html "$fork")"$'\n'
      FAIL_MSG+="<b>Branch:</b> $(escape_html "$branch")"$'\n'
      FAIL_MSG+="<b>Upstream:</b> $(escape_html "$upstream")"$'\n\n'
      FAIL_MSG+="📝 <b>Log:</b>"$'\n<pre>'$(escape_html "$ERROR_LOG")'</pre>'

      send_telegram "$FAIL_MSG" "HTML"
  fi

done < <(jq -c '.[]' "$CONFIG")

# ================= FINAL REPORT =================
if [ "$TOTAL" -eq "$NOCHANGE" ]; then
    echo "ℹ️ No changes detected across all $TOTAL repositories. No Telegram notification sent."
    exit 0
fi

REPORT="📊 <b>Github 上游同步报告</b>"$'\n'
REPORT+="🕒 <b>时间：</b>${TZ_TIME}"$'\n\n'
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

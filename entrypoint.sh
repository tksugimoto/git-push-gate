#!/bin/sh
set -eu
export GIT_TERMINAL_PROMPT=0   # 認証に失敗しても、端末で入力を求めない（HTTPS のとき）
# オプションはなるべく長い形で書く（短い形のままのものは、busybox・OpenSSH・git に長い形がないもの）
fail() { echo "entrypoint: $*" >&2; exit 1; }
# 設定の間違いは、見つけるたびに止めず、まとめて表示してから止める（直しては起動し直す、を繰り返さずに済むように）。
# ここから report_problems までは、確かめるだけで、何も書き込まない
problems=""
problem() { problems="$problems  - $*
"; }
report_problems() {
  [ -z "$problems" ] && return 0
  printf 'entrypoint: 設定に問題があるため起動できません:\n%s' "$problems" >&2
  exit 1
}
NEWLINE='
'
CONFIG_DIR=/config          # github_key と known_hosts（または github_token）、client_keys.pub を置いたディレクトリ（読み取り専用でマウント）
REPO=/srv/git/repo.git  # root で操作できるよう、Dockerfile で safe.directory に登録してある
gate_git() { git --git-dir="$REPO" "$@"; }

UPSTREAM=${UPSTREAM:-}
[ -n "$UPSTREAM" ] || problem "UPSTREAM がありません（例: git@github.com:owner/repo.git、PAT なら https://github.com/owner/repo.git）"
protected_branches="${PROTECTED_BRANCHES:-main develop}"   # 既定値はここだけ（フックは gate.protected を読む）
case "$protected_branches" in
  *[*?[]*) problem "PROTECTED_BRANCHES にパターンは使えません（ブランチ名を完全一致で列挙）: $protected_branches" ;;
  *)
    # 空白だけなどで 0 件になると何も守らないので拒否。区切りは空白 1 つにそろえる
    # shellcheck disable=SC2086
    set -- $protected_branches; [ $# -gt 0 ] || problem "PROTECTED_BRANCHES が空です"; protected_branches="$*"; set -- ;;
esac
# 許可する接頭辞（空白区切り。例: "agent/ claude/"）。設定すると、それ以外のブランチは作成・更新・削除させない
allowed_prefixes="${ALLOWED_BRANCH_PREFIXES:-}"
case "$allowed_prefixes" in
  *[*?[]*) problem "ALLOWED_BRANCH_PREFIXES にパターンは使えません（接頭辞を列挙）: $allowed_prefixes" ;;
esac

# クライアント（devcontainer）の公開鍵。1 行に 1 つの公開鍵（種類、base64、省略できるコメント）だけを許す。
# オプション（from= など）付きの行や、人間がエージェントの出力を貼るときに紛れ込んだ余計な文字は、起動を止めて知らせる
client_keys=""
if [ -f "$CONFIG_DIR/client_keys.pub" ]; then
  client_keys=$(grep -Ev '^[[:space:]]*(#|$)' "$CONFIG_DIR/client_keys.pub" || true)
  key_line='(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/]+=*( [A-Za-z0-9@._-]+)?'
  if [ -n "$client_keys" ] && printf '%s\n' "$client_keys" | grep -Evxq "$key_line"; then
    problem "$CONFIG_DIR/client_keys.pub には、「種類 公開鍵 [コメント]」の形の行だけを書いてください（オプションや余計な文字は使えない）"
  fi
else
  problem "$CONFIG_DIR/client_keys.pub がありません（空のファイルでよい）"
fi

# GitHub への接続は、SSH 鍵（github_key）か PAT（github_token、HTTPS）のどちらか一方
# 両方あるときは、どちらを使うつもりか分からないので、UPSTREAM の形や中身は確かめない
# （「PAT なら UPSTREAM を https に」なども表示すると、鍵を使うつもりの人が UPSTREAM を誤って直しかねない）
if [ -e "$CONFIG_DIR/github_token" ] && [ -e "$CONFIG_DIR/github_key" ]; then
  problem "$CONFIG_DIR に github_key と github_token の両方があります（どちらか一方にしてください）"
  auth_method=both
elif [ -e "$CONFIG_DIR/github_token" ]; then
  auth_method=token
else
  auth_method=key
fi
# UPSTREAM は 1 行だけ（grep は行ごとに調べるので、正しい行を足した複数行がすり抜けないように）
case "$UPSTREAM" in *"$NEWLINE"*) problem "UPSTREAM に改行があります"; UPSTREAM="" ;; esac
# UPSTREAM の形も、接続のしかたに合っていることを確かめる（取り違えて、意図しない認証情報で接続しないように）。
# PAT のときのエラーには UPSTREAM を表示しない（トークンが書かれていると、ログに残るため）
[ -z "$UPSTREAM" ] || [ "$auth_method" = both ] || case "$auth_method:$UPSTREAM" in
  token:https://*)
    # URL にはホスト名・ポート・パスだけを許す（ユーザー名やトークンを URL に書くと、記録やエラーに出る）
    printf '%s\n' "$UPSTREAM" | grep -Exq 'https://[A-Za-z0-9.-]+(:[0-9]+)?/[A-Za-z0-9._/-]+' \
      || problem "UPSTREAM には https://ホスト名/owner/repo.git の形だけを書いてください（ユーザー名やトークンは入れない）" ;;
  token:*) problem "github_token を使うときは、UPSTREAM を https://github.com/owner/repo.git の形にしてください" ;;
  key:http://*|key:https://*) problem "UPSTREAM が HTTPS です。SSH 鍵なら git@github.com:owner/repo.git の形に、PAT なら $CONFIG_DIR/github_token を置いてください" ;;
esac
if [ "$auth_method" = token ]; then
  # トークンは 1 行で、GitHub のトークンに使われる文字（英数字と _）だけ。credential helper の出力に、別の行を紛れ込ませないように
  if ! github_token=$(cat "$CONFIG_DIR/github_token" 2>/dev/null); then
    problem "$CONFIG_DIR/github_token を読めません（ファイルであること、コンテナの root が読めることを確かめてください）"
  else
    case "$github_token" in
      ''|*[!A-Za-z0-9_]*) problem "$CONFIG_DIR/github_token には、トークンを 1 行だけ書いてください（英数字と _ のみ。前後に空白を付けない）" ;;
      *) [ "${#github_token}" -ge 20 ] || problem "$CONFIG_DIR/github_token が短すぎます（トークンを書いてください）" ;;
    esac
  fi
elif [ "$auth_method" = key ]; then
  for file in github_key known_hosts; do
    [ -s "$CONFIG_DIR/$file" ] || problem "$CONFIG_DIR/$file がありません（PAT を使うなら、代わりに github_token を置く）"
  done
fi
report_problems

GITHUB_KEY=/home/git/.ssh/github_key
GITHUB_TOKEN_FILE=/home/git/github_token
AGENT_DIR=/run/git-push-gate
agent_socket=""
ssh_command=""
if [ "$auth_method" = token ]; then
  upstream_origin=$(printf '%s\n' "$UPSTREAM" | sed 's|^\(https://[^/]*\)/.*|\1|')
  install --owner git --group git --mode 600 /dev/null "$GITHUB_TOKEN_FILE"
  printf '%s\n' "$github_token" > "$GITHUB_TOKEN_FILE"
  unset github_token
  echo "entrypoint: GitHub には PAT（HTTPS）で接続します: $upstream_origin" >&2
else
  rm -f "$GITHUB_TOKEN_FILE"   # 前の起動で PAT を使っていたときのもの
  # 止まった接続が後の push をすべて待たせないよう、タイムアウトを付ける（BatchMode: 対話的な入力を求めない）
  SSH_OPTIONS="-o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/etc/ssh/github_known_hosts -o BatchMode=yes -o ConnectTimeout=30 -o ServerAliveInterval=15 -o ServerAliveCountMax=4"

  # GitHub 用の秘密鍵とホスト鍵（git ユーザーだけが読める）
  install --owner git --group git --mode 600 "$CONFIG_DIR/github_key" "$GITHUB_KEY"
  install --owner root --group root --mode 644 "$CONFIG_DIR/known_hosts" /etc/ssh/github_known_hosts

  if ssh-keygen -y -P '' -f "$GITHUB_KEY" >/dev/null 2>&1; then
    # パスフレーズなし: 鍵ファイルを直接使う
    ssh_command="ssh -i $GITHUB_KEY $SSH_OPTIONS"
  else
    # パスフレーズ付き: コンテナ内の ssh-agent に、人間が unlock で一度だけ読み込ませる
    [ -s "$CONFIG_DIR/github_key.pub" ] || fail "パスフレーズ付きの鍵には $CONFIG_DIR/github_key.pub も必要です"
    install --owner git --group git --mode 644 "$CONFIG_DIR/github_key.pub" "$GITHUB_KEY.pub"
    install --directory --owner git --group git --mode 700 "$AGENT_DIR"
    agent_socket="$AGENT_DIR/agent.sock"
    rm -f "$agent_socket"
    su -s /bin/sh git -c "ssh-agent -a $agent_socket" >/dev/null
    # -i に公開鍵を渡すと、エージェント内の対応する鍵だけを使う
    ssh_command="ssh -i $GITHUB_KEY.pub -o IdentityAgent=$agent_socket $SSH_OPTIONS"
    echo "entrypoint: 鍵はロックされています。ホストで次を実行してください: docker compose exec git-push-gate unlock" >&2
  fi
fi

# クライアント（devcontainer）の公開鍵を、強制コマンド付きで登録（形は上で確かめた）
# 空でも起動する（devcontainer の client/setup.sh が鍵を作るには、先にゲートのホスト鍵が要るため）。誰も push できない
[ -n "$client_keys" ] || echo "entrypoint: 警告: $CONFIG_DIR/client_keys.pub に公開鍵がないので、まだ誰も push できません" >&2
if [ -n "$client_keys" ]; then
  printf '%s\n' "$client_keys" | sed 's|^|command="/usr/local/bin/git-push-gate",restrict |' > /home/git/.ssh/authorized_keys
else
  : > /home/git/.ssh/authorized_keys
fi
chown git:git /home/git/.ssh/authorized_keys && chmod 600 /home/git/.ssh/authorized_keys
# 登録した鍵のフィンガープリントを出す（docker compose logs で、意図した鍵だけか確かめられる）
if [ -n "$client_keys" ]; then
  echo "entrypoint: 登録したクライアントの鍵:" >&2
  ssh-keygen -l -f /home/git/.ssh/authorized_keys >&2 || fail "クライアントの鍵を読めません"
fi

[ -d "$REPO" ] || git init --quiet --bare "$REPO"
# /srv/git は git ユーザーの持ち物なので、root が書き込む前に、シンボリックリンクに差し替えられていないか確かめる
for path in "$REPO" "$REPO/config" "$REPO/hooks" "$REPO/hooks/pre-receive"; do
  [ ! -L "$path" ] || fail "$path がシンボリックリンクです"
done
gate_git config remote.upstream.url "$UPSTREAM"   # fetch refspec は付けない
# 前の起動で使った接続のしかたの設定は、消してから書き直す
gate_git config --unset core.sshCommand || true
gate_git config --remove-section credential 2>/dev/null || true
for section in $(gate_git config --name-only --get-regexp '^credential\..*\.helper$' 2>/dev/null | sed 's/\.helper$//' || true); do
  gate_git config --remove-section "$section" || true
done
gate_git config --remove-section http 2>/dev/null || true
if [ "$auth_method" = token ]; then
  # トークンは、ファイルから読んで git に渡す（URL にもコマンドラインにも書かないので、記録や ps に出ない）。
  # UPSTREAM のホストにだけ渡す
  gate_git config "credential.$upstream_origin.helper" \
    "!f() { [ \"\$1\" = get ] || exit 0; echo username=x-access-token; printf 'password=%s\\n' \"\$(cat $GITHUB_TOKEN_FILE)\"; }; f"
  # 止まった接続は、fetch・ls-remote・push のそれぞれの時間の上限（timeout）で打ち切る。
  # http.lowSpeedLimit は使わない（GitHub が大きな push を処理している間の、通信の少ない時間で打ち切ってしまう）
else
  gate_git config core.sshCommand "$ssh_command"
fi
if [ -n "$agent_socket" ]; then
  gate_git config gate.agentSocket "$agent_socket"
else
  gate_git config --unset gate.agentSocket || true
fi
gate_git config gate.protected "$protected_branches"
# 許可する接頭辞（パターンは上で拒否済み）。区切りは空白 1 つにそろえる
# shellcheck disable=SC2086
set -- $allowed_prefixes; allowed_prefixes="$*"; set --
# 制限なしは「*」と書く（フックは、設定を読めなければ拒否する。パターンは上で拒否しているので取り違えない）
gate_git config gate.allowedPrefixes "${allowed_prefixes:-*}"
# 壊れたオブジェクト（同じ名前の項目が 2 つある木など）は受け付けない
gate_git config receive.fsckObjects true
# 変な mode（40777 や 100600 など）も拒否する（既定では警告だけで、ls-tree は正規化して表示する）
gate_git config receive.fsck.badFilemode error
# bare リポジトリの HEAD が指すブランチ（master など）の削除を receive-pack が拒否すると、
# GitHub では削除済みなのにクライアントには失敗と返るので、拒否させない（保護は pre-receive が行う）
gate_git config receive.denyDeleteCurrent ignore
# receive-pack が裏で起動する gc は、ロックのファイル記述子を引き継いで次の push を待たせるので止める
gate_git config receive.autogc false
# 受け付ける大きさの上限（ボリュームを埋められないように）
gate_git config receive.maxInputSize "${MAX_PUSH_SIZE:-500m}"
# 受け取ったもの（fetch と push）は常にパックのまま置き、緩いオブジェクトにしない。
# 緩いオブジェクトがあれば、どれも使われていないもの（拒否した push の証明書など）と分かり、すぐ消せる
gate_git config fetch.unpackLimit 1
gate_git config receive.unpackLimit 1
install --owner root --group root --mode 755 /usr/local/share/git-push-gate/pre-receive "$REPO/hooks/pre-receive"
chown --recursive --no-dereference git:git "$REPO"   # シンボリックリンクの先を変えない
chown --no-dereference root:root "$REPO/hooks" "$REPO/hooks/pre-receive" "$REPO/config"
chmod 644 "$REPO/config"

# ホスト鍵はボリュームに置き、コンテナを作り直しても変わらないようにする（クライアントの known_hosts が合うように）
HOST_KEY_DIR=/srv/git/ssh_host_keys
install --directory --owner root --group root --mode 700 "$HOST_KEY_DIR"
[ -s "$HOST_KEY_DIR/ssh_host_ed25519_key" ] || ssh-keygen -q -t ed25519 -N '' -C git-push-gate -f "$HOST_KEY_DIR/ssh_host_ed25519_key"

# 最初の fetch（全履歴）は時間がかかるので、push の前に時間制限なしで済ませておく。
# UPSTREAM・鍵・known_hosts・トークンの間違いもここで分かる。パスフレーズ付きの鍵は unlock の後に行う
if [ -z "$agent_socket" ]; then
  su -s /bin/sh git -c "git --git-dir=$REPO fetch --prune --no-tags --quiet upstream '+refs/heads/*:refs/heads/*'" \
    || echo "entrypoint: 警告: GitHub から fetch できません（UPSTREAM・鍵・known_hosts・トークンを確認してください）" >&2
fi
# push の中では gc を止めているので、起動時に整理する（push を受け付ける前なのでロックは要らない）。
# どこからも使われていないオブジェクト（拒否された push の証明書など）も、すぐ消す（ゲートは GitHub の写しなので、消して困るものはない）
# 前の版で作られた、使われている緩いオブジェクトはパックにまとめる（repack -d）
su -s /bin/sh git -c "git --git-dir=$REPO gc --auto --quiet && git --git-dir=$REPO prune --expire=now && git --git-dir=$REPO repack -d --quiet" \
  || echo "entrypoint: 警告: gc に失敗しました" >&2
exec /usr/sbin/sshd -D -e -h "$HOST_KEY_DIR/ssh_host_ed25519_key"

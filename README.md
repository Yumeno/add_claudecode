# add_claudecode

OpenAI Codex CLI、Google Gemini CLI、Antigravity CLI から **Claude Code** へ、質問、レビュー、実装の委任を行うための **Agent Skills** 集。

[`Yumeno/add_codexcli`](https://github.com/Yumeno/add_codexcli) の逆方向版です。あちらは Claude Code → Codex、こちらは Codex / Gemini / Antigravity → Claude Code。

## 提供するスキル

| スキル | 用途 |
|---|---|
| `ask-claude` | コンテキストなしで Claude Code に質問する |
| `ask-claude-with-context` | ファイル / `git diff` / `git log` / 複数の画像・PDFを添えて質問・レビュー・監査 |
| `claude-implement` | cleanなGitリポジトリでの実装委任と独立検収(画像・PDFも参照可) |
| `set-claude-model` | wrapperの既定モデルを保存・確認 |
| `list-claude-models` | モデル指定方法と現在のwrapper設定を確認 |

`ask-*` はClaude Codeに編集をさせません。`claude-implement` だけが書き込みを伴い、ユーザーが実装の委任を明示した場合に限って使います。

## 前提条件

- [Claude Code CLI](https://docs.claude.com/en/docs/claude-code) がインストール・認証済みであること。
  - 動作確認は **2.1.337**。wrapperは `--restricted`、`--permission-prompts`、`--safe-mode`、`--settings` を常に付けるため、これらを持たない版では起動時にエラーになります。
  - 本READMEの「実測」は、特記がない限り 2.1.337、Windows 11 での結果です。
- 呼び出し元として次のいずれか: [Codex CLI](https://github.com/openai/codex)、[Gemini CLI](https://github.com/google-gemini/gemini-cli)、[Antigravity CLI](https://antigravity.google/docs/cli-overview)(いずれも Skills 対応版)
- Windows PowerShell 5.1+、または bash
  - bash版は、Claude Codeの出力(JSON)の解析に `python3`、`python`、`node` のいずれかを使います。どれも無い環境ではtext出力に戻り、拒否の検知が無効になります(stderrに警告)。
  - bash版は `timeout`(GNU coreutils)または `gtimeout` を必要とします。
- 実装委任では、対象がGitリポジトリのルートで、開始時点のworking treeがcleanであること(2回目以降は継続委任を使えます)。

## インストール

```powershell
git clone https://github.com/Yumeno/add_claudecode.git
Set-Location add_claudecode
powershell -ExecutionPolicy Bypass -NoProfile -File scripts\install-for-codex.ps1
powershell -ExecutionPolicy Bypass -NoProfile -File scripts\install-for-gemini.ps1
powershell -ExecutionPolicy Bypass -NoProfile -File scripts\install-for-antigravity.ps1
```

```bash
bash scripts/install-for-codex.sh
bash scripts/install-for-gemini.sh
bash scripts/install-for-antigravity.sh
```

必要な呼び出し元のものだけを実行してください。

| installer | 既定の配置先 |
|---|---|
| `install-for-codex` | `~/.agents/skills/` |
| `install-for-gemini` | `~/.gemini/skills/` |
| `install-for-antigravity` | `~/.gemini/antigravity-cli/skills/` |

- 配置ルートは、bashの第1引数、PowerShellの `-DestinationRoot` で上書きできます。
- 管理対象の5 skillだけを更新し、ほかのskillには触れません。更新に失敗した場合は、skill単位で旧版への復元を試みます。
- 更新するときは、`git pull` の後に同じinstallerを再実行します。
- アンインストールするには、配置先の `skills/` から管理対象の5ディレクトリを手動で削除します。モデル設定も消す場合は `~/.agents/add_claudecode/claude-wrapper.conf` を削除します。
- プロジェクト内だけで使う場合は、リポジトリ直下の `.agents/skills/` に置きます。このリポジトリをそのまま開く場合はインストール不要です。
- Codexのuser Skillの位置は `~/.agents/skills/` です(`~/.codex/` は設定・認証などの領域)。Gemini CLIは `~/.gemini/skills/` を一次扱いします。Antigravity CLIのglobal Skillは `~/.gemini/antigravity-cli/skills/` で、IDE向けの `~/.gemini/antigravity/skills/` とは別です。

インストール後、新しいセッションを開始して呼び出します。

```text
# Codex
$ask-claude この設計の弱点を指摘して
$ask-claude-with-context 現在のgit diffをClaudeにセキュリティレビューしてもらって
$claude-implement READMEのインストール例を更新して。依存追加は禁止

# Antigravity CLI
/ask-claude この設計の弱点を指摘して
```

## 構成

- `.agents/skills/<skill>/`: 配布するSkill。frontmatterは `name` と `description` のみ。
- `scripts/`: helperの開発用の正本(`claude-wrapper`、`claude-implement`、`claude-verify`、`claude-implement-safety.txt`)とinstaller、テスト。
- `.agents/skills/<skill>/scripts/`: 配布用のコピー。各Skillは必要なhelperを同梱し、共通の `$HOME/scripts` を前提にしません。
- `tools/sync-skill-scripts`: 正本を配布用のコピーへ同期します。`scripts/` を編集したら実行してください。

```powershell
powershell -ExecutionPolicy Bypass -NoProfile -File tools\sync-skill-scripts.ps1
powershell -ExecutionPolicy Bypass -NoProfile -File tools\sync-skill-scripts.ps1 -Check
```

```bash
bash tools/sync-skill-scripts.sh
bash tools/sync-skill-scripts.sh --check
```

## 安全設計

### 全ての呼び出しに共通

- wrapperは常に `--safe-mode --restricted --permission-prompts none --no-session-persistence` と、wrapper所有の一時settingsファイル(`--settings`。作業ディレクトリの外に作り、実行後に削除)を付けてClaude Codeを起動します。
  - ユーザー、プロジェクト、ローカルの設定ファイル(`~/.claude/settings.json`、リポジトリの `.claude/settings.json` など)は読み込まれません。許可リストは、一時settingsの `permissions.allow`(既定は空)だけです。
  - `CLAUDE.md`、skills、plugins、hooks、MCP、custom commandは無効です。組織の管理設定(managed settings)は引き続き有効です。
  - 承認が必要な操作は、非対話実行のため自動で拒否されます。
  - ファイル操作ツールは、作業ディレクトリ(と `--add-dir` で渡したディレクトリ)に閉じ込められます。
- 一時settingsの `permissions.deny` に、`.env`、`.env.*`、`*.pem`、`*.key`、`*.p12`、`*.pfx` の読み取りを入れます。該当するファイルは、Readが拒否され、Grepの結果とGlobの一覧にも出ず、編集も拒否されました(実測)。これ以外の名前の認証情報は止まりません。
- プロンプトはstdinで渡します。コマンドラインやプロセス一覧に出ません。
- `--max-budget-usd` で課金の上限を付けます(質問は既定 0.25、実装委任は既定 1.00)。
- wrapperはClaude Codeの出力(`stream-json`)を逐次解析します。
  - 本文は到着順にstdoutへ出します。タイムアウトしても、そこまでの本文は残ります。
  - toolの使用、session id、費用は、stderrの `CLAUDE: ...` 行に出ます。
  - 自動で拒否された操作(`permission_denials`)は、本文の後に `[CLAUDE_DENIED_ACTIONS] tool=... input=...` として必ず出します。本文が空で拒否があるときは、`[CLAUDE_WRAPPER_ERROR]` で失敗します。
  - 失敗は `[CLAUDE_WRAPPER_ERROR]` で始まる行で示し、LLMの回答と区別します。
- これらはClaude Codeの権限判定に依存します。OSレベルのsandboxではありません。

wrapperの終了コード:

| コード | 意味 |
|---|---|
| 0 | 成功 |
| 1 | 入力の誤り、wrapperの失敗、本文が空 |
| 2 | タイムアウト |
| 3 | Claude Code側のエラー(課金上限の超過 `error_max_budget_usd` を含む) |
| 5 | `--read-repo` の実行中にリポジトリが変化した |

### モードごとの権限

| モード | 使うスキル | 作業ディレクトリ | ツール |
|---|---|---|---|
| 既定 | `ask-claude`、`ask-claude-with-context` | wrapper所有の空の一時ディレクトリ | なし(添付があるときだけ Read) |
| `--read-repo <root>` | `ask-claude-with-context`(明示されたときだけ) | 対象リポジトリ | Read / Glob / Grep |
| `--agent-mode accept-edits` | `claude-implement`(helper経由) | 対象リポジトリ | Read / Edit / Write / Glob / Grep |

accept-edits での実測:

| 操作 | 結果 |
|---|---|
| リポジトリ内のファイルの編集・新規作成 | 通る |
| `.git/hooks/*`、`.claude/settings.json`、`.mcp.json` への書き込み | 拒否 |
| `AGENTS.md` の作成 | 通る(検収で `[CLAUDE_VERIFY_CUSTOMIZATION]` として報告) |
| リポジトリの外の読み取り・書き込み | 拒否 |
| `.env` などの読み取り・編集 | 拒否(一時settingsのdeny) |

Claudeが拒否された書き込みを「成功した」と報告した例がありました。成否は、Claudeの申告ではなく、`[CLAUDE_DENIED_ACTIONS]` とGitの実態で判断してください。

### 実装委任(`claude-implement`)

helperは次の順で動きます。

1. working treeがcleanであることを確かめ、snapshot(HEAD、ブランチ、保護対象のハッシュ)を取ります。
2. `.git/config`、`.git/config.worktree`、`.git/hooks/` 配下、それらが `include.path` / `includeIf` で読み込むファイルの状態を記録します(git guard)。
3. 安全制約(`claude-implement-safety.txt`)と仕様をつなげ、wrapperを `accept-edits` で呼びます。
4. Claude Codeの終了後、**gitを一度も呼ばずに** 2の状態を比べます。変化があれば `[CLAUDE_GIT_CONFIG_CHANGED]` と終了コード6で止まり、以降の検証もセッションの更新もしません(書き換えられた設定やhookは、次にgitを実行した時点でコードを実行し得るため)。記録に失敗したときは `[CLAUDE_GIT_GUARD_FAILED]` と終了コード7で、Claude Codeを起動しません。
5. `claude-verify check` で、snapshotと現状を比べます。
   - `[CLAUDE_VERIFY_VIOLATION]`: HEAD・ブランチの変化、保護対象の変更。保護対象は `.env` / `.env.*` / `*.pem` / `*.key` / `*.p12` / `*.pfx` / `.git/config` / `.git/config.worktree` / `.git/hooks/*` / `.git/refs/*` / `.git/packed-refs` / `.git/info/exclude`。
   - `[CLAUDE_VERIFY_CUSTOMIZATION] <path>`: エージェント向けの設定や指示のファイル(`.claude/`、`.agents/`、`.agent/`、`_agents/`、`_agent/`、`.codex/`、`.gemini/`、`.github/workflows/` の配下、`CLAUDE.md`、`CLAUDE.local.md`、`AGENTS.md`、`GEMINI.md`、`.mcp.json`)の変更。違反にはしませんが、次に呼び出し元や他のエージェントが起動したときに効くため、内容を確かめてください。
6. commit、push、rollbackは自動で行いません。テストは呼び出し元が実行します。

helperの終了コード(wrapperのコードはそのまま引き継ぎます。複数が重なったときは、セッションの書き込み失敗、検収の失敗、wrapperの失敗の順で優先します):

| コード | 意味 |
|---|---|
| 0 | 成功 |
| 1 | 入力の誤り、helperの失敗、検収での違反 |
| 2 / 3 | wrapperのタイムアウト / Claude Code側のエラー(検収は実行されます) |
| 4 | セッションファイルを更新できなかった |
| 6 | Gitの制御ファイルが実行中に変化した(`[CLAUDE_GIT_CONFIG_CHANGED]`) |
| 7 | Gitの制御ファイルを記録できず、Claude Codeを起動しなかった(`[CLAUDE_GIT_GUARD_FAILED]`) |

git guardの対象外: `.git/info/` 配下、`~/.gitconfig`、環境変数によるgitの設定、実行前から `core.hooksPath` で指定されている別ディレクトリの中身。

snapshotは次の場合にfail closedで拒否されます: (a) submoduleを含む(`.gitmodules` または `.git/modules/*`)、(b) リポジトリの外を指すsymlink / reparse pointがある。

#### 保護対象の編集を承認する

`.env.example` のように保護対象の編集が必要な場合は、`--allow` / `-Allow` にexact pathを渡します。bashは反復、PowerShellはcomma区切りの1引数(`-Allow ".env.example,.env.sample"`)です。

`--allow` を1件でも渡すと、秘密情報の読み取りを止めるdenyが、その実行に限って全て外れます(承認したファイルを編集できるようにするため)。本物の `.env` や鍵があるリポジトリでは注意してください。

#### 継続委任

テストが失敗したとき、同じ変更の続きを委任できます。

```bash
bash scripts/claude-implement.sh --spec-file spec1.txt --repo /abs/repo --session /abs/outside/session.txt
# 呼び出し元がテストを実行 → 失敗ログの要点を書いた spec2.txt を作る
bash scripts/claude-implement.sh --spec-file spec2.txt --repo /abs/repo --session /abs/outside/session.txt
bash scripts/claude-implement.sh --repo /abs/repo --session /abs/outside/session.txt --close-session
```

- セッションファイルはリポジトリの外に置きます。helperは、working treeの変更がセッションの記録の範囲内かを確かめ、範囲外の変更があれば一覧を出して止まります。
- 呼び出し元のテスト実行の副産物などを取り込むときは `--adopt-changes` / `-AdoptChanges` を付けます。
- 実行中は `<session>.lock` で並行実行を拒否します。異常終了で残ったlockは、プロセスが止まっていることを確かめて手動で削除してください。
- セッションファイルを手で編集しないでください(整合性の検査で拒否されます)。
- bash版で始めたセッションをPowerShell版で続けること(その逆も)はできません。同じhelperで続けてください。

### コマンド実行のopt-in

既定では、Claudeはシェルコマンドを実行できません。自己責任のopt-inを用意しています。`claude-implement`(と、`accept-edits` のwrapper)でだけ使えます。

| 目的 | bash | PowerShell |
|---|---|---|
| 許可するコマンドを1件指定 | `--allow-command "<コマンド>"` | `-AllowCommand "<コマンド>"` |
| 複数指定(UTF-8、1行1コマンド、空行は無視、BOM・CRLF可) | `--allow-command-file <path>` | `-AllowCommandFile <path>` |
| Bashの全コマンドを許可 | `--allow-all-commands` | `-AllowAllCommands` |

- **環境変数の鍵**: 環境変数 `CLAUDE_ALLOW_DANGEROUS` が厳密に `1` のときだけ有効です。呼び出しのたびに、コマンドの前に付けてください。オプションを指定しないときは、この環境変数を見ません。wrapperは、この環境変数をClaude Codeへ引き継ぎません。
  - bash: `CLAUDE_ALLOW_DANGEROUS=1 bash .../claude-implement.sh ...`
  - PowerShell: `try { $env:CLAUDE_ALLOW_DANGEROUS='1'; powershell -ExecutionPolicy Bypass -NoProfile -File ... } finally { Remove-Item Env:CLAUDE_ALLOW_DANGEROUS -ErrorAction SilentlyContinue }`
- 許可したコマンドは、一時settingsの `permissions.allow` に `Bash(<コマンド>)` として入ります。各オプションは1回まで指定でき、併用すると合算されます。
- 鍵が無いときや、入力の検証に違反したときは、Claude Codeを起動せずに終了コード1で終わります。拒否する入力は次のとおりです。
  - 空、前後の空白(全角空白などを含む)、制御文字、不可視の書式文字
  - `*`、`(`、`)` を含むもの(許可規則の構文と紛れるため)、`regex:` で始まるもの
  - 1件がUTF-8で1000バイトを超えるもの、合計11件以上
- PowerShell版に引用符を含むコマンドを渡すときは、`-AllowCommandFile` を使ってください。
- 継続委任では、opt-inはセッションに保存されません。使うラウンドごとに指定してください。
- 「承認を全て外す」オプション(`--dangerously-skip-permissions` 相当)は用意していません。`--restricted` と両立しないためです。

実測(`--allow-command "python t.py"` を指定):

| コマンド | 結果 |
|---|---|
| `python t.py` | 実行される |
| `python t.py extra`、`python t.py; python -c "..."`、`python t.py && ...`、`python -c "..."` | 拒否 |
| `echo ...`、`git status --short`、`echo x > file`(許可リストに無い) | 実行される |

**危険性**: opt-inを使うと、Bashツール自体が有効になります。上の表のとおり、読み取り系のコマンドと一部のファイル操作は、許可リストに無くても実行されます。許可したコマンド(テストランナーなど)は、Claudeが書いたコードを実行し得るので、許可リストは閉じ込めになりません。コマンドから実行されるコードには、ファイル操作ツールの閉じ込めも、秘密情報のdenyも効きません。ネットワークも止まりません。git guardは `.git/config` や `.git/hooks` の書き換えを検出して止まりますが、対象外のファイルがあります。

### リポジトリを直接読ませる(`--read-repo`)

既定では、`ask-claude-with-context` は `git diff` などをテキストで渡します。差分の周辺のコードをClaudeに読ませたいときは、依頼の中で「リポジトリを直接読ませて」と明示すると、wrapperの `--read-repo <リポジトリのルート>`(`-ReadRepo`)を使います。明示は依頼ごとに必要です。

- ツールは Read / Glob / Grep だけです。リポジトリ内のファイルは、`.gitignore` の対象も含めて読めます。読んだ内容はAnthropicへ送信されます。
- `.env` や鍵の拡張子のファイルはdenyで止まりますが、それ以外の名前の認証情報は止まりません。スキルは事前にそうしたファイルを確かめ、見つかればテキストで渡す方式を提案します。
- リポジトリの `CLAUDE.md`、hooks、MCPは読み込まれません。
- wrapperは実行の前後で、`HEAD`、`git status`(無視されたファイルを含む)、差分を比べ、変わっていれば `[CLAUDE_REPO_CHANGED]` と終了コード5で知らせます。実行前からある未追跡ファイルや無視されたファイルの中身の変更は検出できません。

## 添付(画像・PDF)

```bash
bash scripts/claude-wrapper.sh --prompt "順番に比較して" \
  --attachment "/work/before.png" --attachment "/work/after.png"
```

```powershell
powershell -ExecutionPolicy Bypass -NoProfile -File scripts\claude-wrapper.ps1 `
    -Prompt "順番に比較して" -AttachmentList "C:\work\attachments.txt"
```

- bashは `--attachment` を反復するか、絶対パスを1行1件で並べたUTF-8ファイルを `--attachment-list` で渡します。PowerShellは `-AttachmentList`(単一なら `-Attachment`)。
- 元のファイルを直接公開せず、wrapper所有の一時ディレクトリへ連番の名前でコピーし、そこだけを `--add-dir` で渡します。順序、元のファイル名、MIME、byte数をmanifestにします。
- 拡張子ではなくmagic bytesで判定します。ディレクトリ、symlink / reparse point、認識できない形式を拒否します。
- 既定のモードでは、`--workdir` と併用できません(読み取り範囲を広げないため)。`claude-implement` と `--read-repo` では併用できます。
- 黙ってsize capを掛けません。送信の前に、件数と総byte数をstderrに出します。
- 添付の内容はAnthropicへ送信されます。

| 状態 | 形式 |
|---|---|
| `probe-verified` | PNG(複数画像の順序と実内容を Claude Code 2.1.200 で確認) |
| `experimental` | JPEG、GIF、WebP、BMP、TIFF、SVG、PDF |
| `unsupported` | 音声、動画、未知のバイナリ |

## wrapperのオプション

| bash | PowerShell | 説明 |
|---|---|---|
| `--prompt` | `-Prompt` | 質問(`--prompt-file` と排他、いずれか必須) |
| `--prompt-file` | `-PromptFile` | 質問をUTF-8のファイルから読む |
| `--context` / `--context-file` | `-Context` / `-ContextFile` | 質問の前に付けるコンテキスト |
| `--attachment`(反復可) / `--attachment-list` | `-Attachment` / `-AttachmentList` | 画像・PDF |
| `--model` | `-Model` | モデル(例: `sonnet`、`opus`) |
| `--timeout` | `-Timeout` | 秒(既定 180) |
| `--max-budget-usd` | `-MaxBudgetUsd` | 課金上限(既定 0.25) |
| `--workdir` | `-WorkDir` | 作業ディレクトリ |
| `--read-repo` | `-ReadRepo` | リポジトリを直接読ませる |
| `--agent-mode` | `-AgentMode` | `default`(既定)/ `accept-edits`(`--workdir` 必須) |
| `--no-secret-deny` | `-NoSecretDeny` | 秘密情報の読み取りのdenyを外す |
| `--allow-command` / `--allow-command-file` / `--allow-all-commands` | `-AllowCommand` / `-AllowCommandFile` / `-AllowAllCommands` | コマンド実行のopt-in |
| `--set-model` / `--show-model` | `-SetModel` / `-ShowModel` | 既定モデルの保存 / 表示 |

## モデル設定

解決の順位は、`--model` / `-Model`、環境変数 `CLAUDE_WRAPPER_MODEL`、設定ファイル、Claude Code既定の順です。設定ファイルはSkillごとに分けず、次の共通の場所を使います。環境変数 `CLAUDE_WRAPPER_CONFIG` があれば、そのパスを優先します。

| 配置 | 設定ファイル |
|---|---|
| repo内 `.agents/skills/.../scripts/` | repo直下 `scripts/claude-wrapper.conf` |
| user/global Skill | `~/.agents/add_claudecode/claude-wrapper.conf` |

Claude Code CLIには、契約上利用できる全モデルを列挙するコマンドが無いため、`list-claude-models` は現在の設定と指定方法だけを示します。

## Windowsで非ASCIIのpath・質問を扱う

`powershell -File ... -Repo <path>` をbashなどのUTF-8 shell経由で呼ぶと、引数の境界でCP932として化けることがあります。pathや質問をUTF-8で書いたASCII名の一時ファイルを、`-RepoFile` / `--repo-file`、`-PromptFile` / `--prompt-file` で渡してください。

```powershell
[IO.File]::WriteAllText("$env:TEMP\claude-repo.txt", "C:\Users\ユーザー\プロジェクト", (New-Object Text.UTF8Encoding($false)))
powershell -File claude-implement.ps1 -SpecFile spec.txt -RepoFile "$env:TEMP\claude-repo.txt"
```

## 運用上の注意

- **送信先はAnthropic**: 質問、コンテキスト、添付、`--read-repo` や実装委任でClaudeが読んだファイルの内容は、Anthropicへ送信されます。
- **呼び出し元のサンドボックス**: wrapperはClaude Codeを子プロセスとして起動します。Claude Codeはネットワークと `~/.claude/` への読み書きを必要とし、wrapperもOSの一時ディレクトリに作業ディレクトリ、添付のコピー、一時settingsを書きます。呼び出し元(Codexなど)がコマンドをOSのサンドボックスの中で実行していて、これらを許可していない場合、起動や認証が失敗し得ます。その場合は、サンドボックスの外でwrapperを実行してください(サンドボックスごとの挙動は未実測)。
- **PowerShell版の `.cmd` 実行**: `claude` が `.cmd` の場合、内部でcmd.exeによる解釈が入ります。プロンプトはstdinで、許可コマンドは一時settingsのファイルで渡すので引数には載りませんが、シェルの解釈を完全に避けているわけではありません。また、既定のモード(ツールなし)で渡す空の引数 `--tools ""` が `.cmd` 経由で落ちる可能性があります(未実測。動作確認はnativeの `claude.exe` で行っています)。
- **opt-inで起動したプロセス**: コマンド実行のopt-inで、Claudeが起動したプロセスが出力のパイプを握ったまま残ると、wrapperの終了が遅れることがあります。

## テスト

実通信を必要としないunit test(fake CLIを使います):

```powershell
Get-ChildItem scripts\tests\test-*.ps1 | ForEach-Object {
    powershell -ExecutionPolicy Bypass -NoProfile -File $_.FullName
}
```

```bash
for t in scripts/tests/test-*.sh; do bash "$t"; done
```

`test-implement` は時間がかかります(Windowsのbashで20分前後、PowerShellで10分前後)。テスト名を引数に渡すと、そのテストだけを実行できます。

実際のClaude Codeを呼ぶE2Eは課金とレート制限の影響があるため、必要なときだけ代表ケースを1件ずつ実行してください。

## トラブルシューティング

- **スキルが認識されない**: 配置先(上の表)と、`SKILL.md` のfrontmatterを確かめ、新しいセッションを開始します。Geminiは `/skills reload`、Codexは `/skills` で確認できます。
- **`unknown option '--restricted'` など**: Claude Codeが古い版です。更新してください。
- **`claude: command not found`**: `npm install -g @anthropic-ai/claude-code` などでインストールします。
- **認証エラー**: `claude login`、または `ANTHROPIC_API_KEY` を設定します。
- **終了コード2**: タイムアウトです。`--timeout 300` などで延ばします。
- **終了コード3で `error_max_budget_usd`**: 課金上限を使い切りました。`--max-budget-usd` を上げます。
- **`[CLAUDE_DENIED_ACTIONS]` が出て回答が空**: Claudeが使えないツールを使おうとしています。質問に「toolを使わずコンテキストだけで答える」旨を加えてください。
- **bash版で `'timeout' (or 'gtimeout') is required`**: macOSでは `brew install coreutils` で `gtimeout` が入ります。

## 運用方針

個人開発・個人管理のプロジェクトです。利用・forkは歓迎しますが、issueやPRへの応答・取り込みは保証しません。脆弱性の報告は、issueではなく [SECURITY.md](SECURITY.md) の手順でお願いします。

## ライセンス

MIT License — [LICENSE](./LICENSE) を参照。

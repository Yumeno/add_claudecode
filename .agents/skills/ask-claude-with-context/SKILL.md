---
name: ask-claude-with-context
description: ファイルの内容、git diff、git log、複数の画像・PDFを添えて、Claude Codeにレビュー、監査、設計相談を依頼する。ユーザーがClaudeによるレビューやコンテキスト付きの確認を明示した場合に使う(例:「Claudeにレビューしてもらって」「Claudeにこのdiffを見せて」)。Claudeの名前が出ていない「レビューして」だけでは使わない。
---

# ask-claude-with-context — コンテキスト付きでClaude Codeに質問する

ファイルの内容や `git diff`、画像・PDFを添えて、Claude Codeに質問・レビュー・監査を依頼する。
添えた内容は全てAnthropicへ送信される。編集はさせない。実装の委任には `claude-implement` を明示的に使う。

## 手順

1. **スクリプトの場所を決める。** この `SKILL.md` のディレクトリ直下の `scripts/` を絶対パスへ解決し、以下 `$SKILL_DIR/scripts` として扱う。現在の作業ディレクトリを前提にしない。

2. **コンテキストを集める。** 依頼に必要なものだけを集め、stdoutをUTF-8の一時ファイル(リポジトリの外)へ保存する。

   | 依頼の種類 | `--mode` / `-Mode` | 集めるもの |
   |---|---|---|
   | レビュー、diff | `review` | `git diff` + `git diff --staged` |
   | セキュリティ、監査 | `security` | 上に加えて変更ファイル一覧、未追跡ファイル一覧 |
   | 履歴 | `log` | `git log --oneline -20` |
   | ファイル指定のみ | `none` | `--file` / `-Path` で指定したファイル |

   ```bash
   TMPCTX=$(mktemp "${TMPDIR:-/tmp}/claude_ctx_XXXXXX")
   bash "$SKILL_DIR/scripts/collect-context.sh" --mode review --file "/path/My Project/foo.ts" > "$TMPCTX"
   ```
   ```powershell
   $tmpCtx = Join-Path $env:TEMP ("claude_ctx_{0}.txt" -f (Get-Random))
   powershell -ExecutionPolicy Bypass -NoProfile -File "$SKILL_DIR\scripts\collect-context.ps1" -Mode review -Path "C:\My Project\foo.ts" |
       Out-File -FilePath $tmpCtx -Encoding UTF8
   ```

   引数全文を渡してキーワードから自動で選ばせる呼び方(`collect-context.sh "<引数全文>"`)も残っているが、何を送るかを自分で決めて `--mode` と `--file` を明示するほうを優先する。何も選べないときは、何を添えるかをユーザーに確かめる。

3. **送信の前に中身を確かめる。** 集めた一時ファイルを読み、秘密情報(資格情報、トークン、鍵、`.env` の内容、個人情報)や依頼に関係のない内容が入っていれば取り除く。取り除けない場合や、外部へ送ってよいか分からない場合は、止まってユーザーに確かめる。黙ってsize capを掛けない(大きすぎるときは、関連する部分だけにするかをユーザーに確かめる)。

4. **wrapperを呼ぶ。**

   ```bash
   bash "$SKILL_DIR/scripts/claude-wrapper.sh" \
       --prompt "<質問本文>" --context-file "$TMPCTX" \
       --attachment "/absolute/path/image-1.png" \
       --attachment "/absolute/path/document.pdf"
   ```
   ```powershell
   powershell -ExecutionPolicy Bypass -NoProfile -File "$SKILL_DIR\scripts\claude-wrapper.ps1" `
       -Prompt "<質問本文>" -ContextFile $tmpCtx -AttachmentList "C:\absolute\attachments.txt"
   ```

   - 添付が無ければattachmentのオプションを省く。bashは `--attachment` をユーザーが指定した順に反復する。PowerShellで複数のときは、絶対パスを1行1件で並べたUTF-8ファイルを `-AttachmentList` で渡す(`-Attachment` は単一用)。
   - 質問本文に日本語などの非ASCII文字があり、PowerShell版をbashなどから呼ぶときは、引数がCP932として化けることがある。`-Prompt` の代わりに、質問をUTF-8で書いたASCII名の一時ファイルを `-PromptFile` / `--prompt-file` で渡す。
   - wrapperは添付を隔離された一時ディレクトリへコピーし、そこだけをClaude Codeへ公開する。質問本文には、コピー後のパスが自動で追記される。自分でパスを埋め込まない。Base64にしてテキストへ埋め込まない。
   - 対応する添付は画像とPDFだけ。音声・動画は対応外で、別の形式に偽装したり、無断で変換して送り直したりしない。

5. **結果を読む。**
   - `[CLAUDE_WRAPPER_ERROR]` で始まる行があれば、Claudeの回答として扱わず、wrapperの失敗として示す(終了コード2はタイムアウト。途中までの回答があれば先に出ている。終了コード3はClaude Code側のエラーで、課金上限の超過もここに入る)。
   - `[CLAUDE_DENIED_ACTIONS] tool=... input=...` は、Claudeが試みて、非対話実行のため自動で拒否された操作。回答があれば併記する。回答が空で失敗したときは、「toolを使わずコンテキストだけで答える」旨を質問に加えて1回だけ再実行する。
   - 成功したときは次の形式で示し、Claudeの指摘は自分でも検証する。

   ```
   ## Claude Code のセカンドオピニオン(コンテキスト付き)

   > 質問: <ユーザーの質問>
   > コンテキスト: <添えたものの要約(例: "git diff", "src/main.ts", 画像2件)>

   <Claude Code の回答>

   ---
   *via Claude Code CLI*
   ```

6. **自分が作った一時ファイルだけを削除する。**

## 権限の範囲(Claude Code 2.1.337で実測)

wrapperは `--safe-mode --restricted --permission-prompts none` と、wrapperが作る一時settings(許可リストは空)でClaude Codeを起動する。ユーザーやプロジェクトの設定ファイルの許可リスト、`CLAUDE.md`、hooks、MCPは持ち込まれない。既定では空の一時ディレクトリで動き、ツールは無い(添付があるときだけRead)。

## リポジトリを直接読ませる(既定では使わない)

既定は、上の手順どおりコンテキストをテキストで渡す。`--read-repo <リポジトリのルートの絶対パス>`(PowerShellは `-ReadRepo`)でClaudeにリポジトリを直接読ませるのは、ユーザーがその依頼の中で明示的に指示したときだけ(例:「リポジトリを直接読ませて」「`--read-repo` で」)。「周辺のコードも見て」のような依頼は明示の指示とみなさず、周辺のファイルをテキストで渡す。前の依頼で使ったことを、次の依頼へ引き継がない。

- このモードでClaudeが使えるツールは Read / Glob / Grep だけ。リポジトリ内のファイルは、`.gitignore` の対象も含めて、列挙していなくても読める。読んだ内容はAnthropicへ送信される。
- `.env`、`.env.*`、`*.pem`、`*.key`、`*.p12`、`*.pfx` の読み取りは、一時settingsのdenyで拒否される(Grepの結果とGlobの一覧にも出ない)。ただし、それ以外の名前の認証情報(`credentials.json`、`id_rsa`、トークンを書いた設定ファイルなど)は止まらない。**実行の前に**、無視されたディレクトリの中も含めて、そうしたファイルが無いかを確かめる。見つかったら `--read-repo` を使わず、既定のテキストで渡す方式を提案する。
- リポジトリの `CLAUDE.md`、hooks、MCP、skillsは読み込まれない(`--safe-mode`)。
- `--read-repo` にはリポジトリのルート(`git rev-parse --show-toplevel`)を渡す。一時のコンテキストファイルはリポジトリの外に作る。`--agent-mode` やコマンド実行のopt-in(`--allow-command` など)は渡さない。
- wrapperは実行の前後で、`HEAD`、`git status`(無視されたファイルを含む)、差分を比べる。変わっていれば `[CLAUDE_REPO_CHANGED]` を出して終了コード5で終わる。そのときは何も戻さずにユーザーへ報告する。実行前からある未追跡ファイルや無視されたファイルの中身の変更は、この比較では検出できない。

## 呼び出し元のサンドボックス

wrapperはClaude Codeを子プロセスとして起動する。Claude Codeはネットワークと `~/.claude/` への読み書きを必要とし、wrapperもOSの一時ディレクトリへファイルを書く。呼び出し元がコマンドをOSのサンドボックスの中で実行していて、これらを許可していない場合、起動や認証が失敗し得る。その場合は、サンドボックスの外での実行をユーザーに求める。

## 前提条件

- Claude Code CLI(2.1.337で動作確認。`--restricted` と `--permission-prompts` を持たない版では動かない)がインストール・認証済み
- `git` がPATHにある(diff / log を使う場合)
- bash版は、JSONの解析に `python3`、`python`、`node` のいずれかを使う。どれも無いとtext出力に戻り、拒否の検知が無効になる(stderrに警告)

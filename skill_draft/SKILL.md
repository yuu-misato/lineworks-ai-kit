---
name: lineworks-ai-setup
description: LINE WORKS の Bot と Supabase と自分（Grok Bot）をつないで、社員の質問に答える AI 秘書を立ち上げるとき、または動いている LINE WORKS AI 秘書が反応しない・署名エラー・返事が届かないときに読む。導入キット（lineworks-ai-kit）を使う。
---

# LINE WORKS AI 秘書の立ち上げ（lineworks-ai-setup）

導入キット（lineworks-ai-kit リポジトリ）を使って、オーナー（社長）の LINE WORKS・Supabase と自分をつなぐ。
人向けの詳しい手順は キットの docs/導入手順.md。ここでは自分が実行する順番と、止まるところを書く。

## 守ること
- 鍵（Client Secret、秘密鍵、Bot Secret、DB 接続文字列、webhook シークレット）をチャットに出さない・頼まない。オーナーには「ファイルで secrets-local/ に置いて」か、setup.sh の非表示入力を案内する。ツールの出力に鍵が出たら、それを返事に引用しない。
- Developer Console の Bot の **「再発行」は押さない・押させない**。押すと動いている Bot が止まる。
- 本番の Supabase に書き込む前（setup.sh 本実行、鍵の入れ直し、許可の変更）は、オーナーの了承を取る。
- 社員に出さない項目・AI の名前はオーナーが決める。勝手に決めない。

## 0. 決めてもらう（オーナーに選択肢で聞く）
- AI の名前（必須。Bot 名・返事の名乗り・ルーチン名になる）
- 会社名、社長の呼び名、tenant slug（英小文字とハイフン）
- 社員を自動で許可するか（組織メンバー全員 role=member で自動許可 / 1 人ずつ）
- 社員に出さない項目（routine_prompt.template.md の一覧から足し引き）

## 1. キットを置いて設定する
1. キットを作業場所に clone。`cp config.example.env config.env`、`mkdir -m 700 secrets-local`。
2. 分かっている値を config.env に入れる（鍵は入れない）。

## 2. LINE WORKS（オーナーがブラウザで行う。自分は案内する）
ブラウザ操作ができるならオーナーのログイン後に代行してよいが、鍵の画面は値を読み上げない。
1. Developer Console → API 2.0 → アプリ追加 → Client ID（config）/ Client Secret（secrets-local/lw_client_secret）、OAuth Scope に bot。
2. Service Account 発行（config）、Private Key 発行 → secrets-local/lw_private_key.pem。
3. Bot 登録（名前 = AI の名前）、Callback は On・URL は後で、1:1 と複数人トーク可。Bot ID（config）、Bot Secret（secrets-local/lw_bot_secret）。
4. 管理者画面 → サービス → Bot → 追加、公開範囲を設定。Domain ID（config）。

## 3. 自分の側（Grok Bot）
1. Supabase コネクタを先方プロジェクトにつなぐ（無ければ add-connector スキル）。
2. webhook で起動するルーチンを作る（routines スキル）。名前「<AI の名前>（LINE WORKS受信）」、通知先なし。
3. webhook URL → config.env の GROKBOT_WEBHOOK_URL。webhook シークレット → secrets-local/grokbot_webhook_secret（自分の環境変数から直接ファイルに書く。値を表示しない）。

## 4. Supabase（シェルで実行）
1. 必要なツール: supabase CLI（`supabase login` 済み）, psql, openssl, curl, python3。
2. `bash setup.sh --check-only` → NG があれば直す。Bot Secret の文字数が Console と合うかオーナーに確かめてもらう。
3. オーナーの了承を得て `bash setup.sh`。
4. 表示された Callback URL を Bot の Callback URL に登録してもらう。
5. `grokbot/routine_prompt.md` をルーチンのプロンプトに入れる。

## 5. テスト
1. `bash ops/test_token.sh` → OK。NG なら Client ID/Secret・Service Account・秘密鍵・Scope。
2. `bash ops/test_callback.sh` → 200、`--bad-sig` → 401。
3. オーナーに 1:1 で話しかけてもらう → `select id,user_id,status,note from lineworks.messages order by id desc limit 5;`
   → オーナーの userId を OWNER_USER_ID に入れ `bash setup.sh --tenant-only`、プロンプトを作り直して差し替え。
4. 返事が届くか: `select id,status,error from lineworks.outbox order by id desc limit 5;`
5. グループと社員アカウントでも試す。member に owner 限定の内容が出ないこと。

## 6. ナレッジ
1. docs/ナレッジ確認シート.md の質問をオーナーに聞く（一度に全部でなく、章ごとに）。
2. 答えを CSV（docs/knowledge_template.csv の形）にまとめ、visibility はシートの決め方で。迷えば owner。
3. オーナーの確認後 `bash ops/import_knowledge.sh <csv>`、`search_knowledge` で member / owner の見え方を確かめる。

## 困ったとき
- callback_failures に invalid_signature → `bash ops/verify_failure.sh`。手元の Bot Secret が合えば `bash ops/set_secret.sh bot_secret --file secrets-local/lw_bot_secret`（psql で Vault に入れ直し、再デプロイ込み。--file を省くと画面に出さずに入力）。合わなければ Console から写し直し（再発行しない）。
- 鍵を入れ直す入口は ops/set_secret.sh（psql で Vault に直接書く）と `bash setup.sh --secrets-only` だけ。Edge Function には鍵を書き込む HTTP の入口は無い。
- 鍵を変えたのに直らない → 関数の 5 分キャッシュ。再デプロイ。
- 自作のテスト POST だけ 401 → pg_net は JSON を並べ替える。テストは ops/test_callback.sh で。
- forward_error → webhook URL / シークレット、ルーチンが動いているか。
- ほかは docs/導入手順.md の「よくある失敗」。

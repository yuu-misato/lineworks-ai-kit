# LINE WORKS AI秘書 導入キット

LINE WORKS の Bot に話しかけると、会社のナレッジをもとに AI 秘書が社長の代わりに答える仕組みを、**先方（導入先）の LINE WORKS・Supabase・Grok Bot** の中に立ち上げるキットです。
AI の名前は導入先が決めます（config.env の AI_NAME）。

## 中身

| パス | 役割 |
|---|---|
| config.example.env | 導入先が決める値の一覧（AI の名前、会社名、Bot ID など）。鍵は書かず置き場所だけ |
| setup.sh | 一括セットアップ（チェック → supabase link / db push → Vault 登録 → 関数デプロイ → テナント登録 → プロンプト生成） |
| supabase/migrations/ | 初期マイグレーション（スキーマ lineworks、全テーブル RLS+FORCE、send_text / search_knowledge） |
| supabase/functions/lineworks-callback | 受信: 署名検証 → 保存 → 許可（同ドメイン自動許可） → Grok Bot へ転送 |
| supabase/functions/lineworks-send | 送信: Service Account の JWT でトークン → Bot API、長文分割 |
| supabase/sql/ | テナント登録・ナレッジ取り込みの SQL（psql 変数で値を渡す） |
| supabase/config.toml | 関数の verify_jwt=false 設定 |
| ops/check_secrets.sh | 鍵の長さ・形式チェック（Bot Secret 文字数、HMAC、PKCS#8、接続文字列） |
| ops/test_token.sh | アクセストークン取得テスト（送信側の鍵） |
| ops/test_callback.sh | 署名付きテスト POST（受信側の鍵）。--bad-sig / --member |
| ops/verify_failure.sh | 本物の署名エラーを手元の Bot Secret で検算 |
| ops/set_secret.sh | Vault の鍵を 1 つ入れ直して再デプロイ |
| ops/import_knowledge.sh | ナレッジ CSV の取り込み |
| grokbot/routine_prompt.template.md | Grok Bot 受信ルーチンのプロンプト（{{AI_NAME}} などのひな形） |
| grokbot/render_prompt.sh | config.env からプロンプトを生成 |
| docs/導入手順.md | 上から順に進める手順書（LINE WORKS / Supabase / Grok Bot / テスト / よくある失敗） |
| docs/ナレッジ確認シート.md | 会社ナレッジを集める質問と visibility の決め方 |
| docs/knowledge_template.csv | ナレッジ CSV のひな形（記入例） |
| skill_draft/SKILL.md | どの Grok Bot でも使える導入スキルの下書き（lineworks-ai-setup） |
| tests/local_pg_test.sh | ローカル PostgreSQL でのマイグレーション・SQL 適用テスト |
| tests/unit_functions.sh | 署名(HMAC)・JWT・分割の単体テスト（deno） |

## 早見

```bash
cp config.example.env config.env && mkdir -m 700 secrets-local   # 値と鍵を用意（docs/導入手順.md 1〜3 章）
bash setup.sh --check-only
bash setup.sh
bash ops/test_token.sh && bash ops/test_callback.sh
```

# Headroom を試す

AIエージェント（Claude Code 等）に送るコンテキストを **プロキシ経由で圧縮** し、トークン消費＝コストを削減する OSS「[Headroom](https://github.com/)」の検証メモ。

- 元記事: <https://zenn.dev/flinters_blog/articles/ac681c42c37cc3>
- 検証日: 2026-07-01 / 環境: macOS (Apple Silicon) + Docker
- インストール版: `headroom-ai 0.28.0`
- **セットアップは Docker Compose で行う**（ホストの Python 環境を汚さない・片付けが `docker compose down` 一発）。venv 版は付録参照。

---

## 1. 仕組み（proxy モードとは）

Claude Code は通常 Anthropic API に直接つなぐが、接続先を Headroom に向けると通信が Headroom を経由する。Headroom が途中で **古いツール出力などを圧縮してから** 本家 API に転送するため、消費トークンが減る。

```
Claude Code ──► localhost:8787 (Headroom proxy / Docker) ──► api.anthropic.com
                     ↑ ここでコンテキストを圧縮してから転送
```

切り替えは環境変数 1 つ:

```bash
ANTHROPIC_BASE_URL=http://127.0.0.1:8787 claude
```

> ⚠️ 全通信が Headroom を経由する = MITM 相当。**ホストのループバックだけに公開**し（compose の `"127.0.0.1:8787:8787"`）、外部公開しない。テレメトリはデフォルト ON なので `HEADROOM_TELEMETRY=off` で無効化する。

### 圧縮方式（コンテンツ種別で異なる）
| 種別 | 手法 | 目安 |
|---|---|---|
| JSON | SmartCrusher（統計的な配列圧縮） | 70〜90% |
| コード | AST 解析（関数本体を省略） | - |
| テキスト | ModernBERT ベースの Kompress | - |

圧縮は非可逆（要約的）。原文は SQLite（コンテナ内 `/root/.headroom/ccr_store.db`）に保持され、必要時に `headroom_retrieve` で取り戻す二段構え。

### 仕組みの補足（`ANTHROPIC_BASE_URL` の正体・認証・料金）

Headroom への切り替えに使う `ANTHROPIC_BASE_URL` は Headroom 独自の裏技ではなく、**Anthropic が公式ドキュメントで案内している標準の仕組み**（LLM gateway 経由でつなぐための環境変数）。誤解しやすい点を整理する。

- **`ANTHROPIC_BASE_URL` は「送信先」を変えるだけ** — どのモデルが応答するかは変えない。任意の中継サーバー（＝ここでは Headroom）にリクエストを向けるための変数。公式扱いなのは *この仕組み* であって、`127.0.0.1:8787` で動くプロキシ本体（Headroom）は当然サードパーティ。
  - 公式Doc: [LLM gateway](https://code.claude.com/docs/en/llm-gateway) / [接続方法](https://code.claude.com/docs/en/llm-gateway-connect)

- **認証は base URL では切り替わらない。決め手は「gateway クレデンシャルを併設したか」**：

  | 設定 | 使われる認証 | 課金・使用制限 |
  |---|---|---|
  | `ANTHROPIC_BASE_URL` **だけ** | 保存済みの claude.ai ログイン（サブスク OAuth）のまま | サブスク側の枠が適用 |
  | `ANTHROPIC_BASE_URL` + `ANTHROPIC_AUTH_TOKEN` / `ANTHROPIC_API_KEY` | API キー / トークン認証に切替 | API 従量課金 |
  | Bedrock / Vertex / Foundry 経由 | 各クラウドの認証（IAM 等） | クラウド側の請求 |

  → 「base URL を変えると自動で API キーモードになる」「ヘッダーが *Claude API* に変わる」といった説明は**不正確**。実際に `/status` の Status タブに出るのは `Anthropic base URL` 行と、クレデンシャル併設時の `Auth token` / `API key` 行、サブスク継続時の `Login method` 行。本検証のように base URL だけ向ける使い方なら**サブスク認証のまま**。

- **料金を左右するのは「最終的にどの契約・どのモデルで処理されたか」**。Headroom を挟むこと自体は課金方式を変えない（上表の通り認証で決まる）。Headroom の効果は *課金単価* ではなく *送るトークン量を減らす* ことでコストを下げる方向（実削減は中央値 4〜5%、§4 参照）。

- **`claude -p`（非対話モード）とは別軸**。`-p` は「対話せず1回実行して終了する実行スタイル」の話で、送信先や認証・料金には無関係。組み合わせも可（`ANTHROPIC_BASE_URL=... claude -p "..."`）。

---

## 2. セットアップ手順（Docker Compose）

### `Dockerfile`
```dockerfile
FROM python:3.12-slim
# proxy 実行に必要な依存込みでインストール（[all] は torch 等で重いので [proxy] で十分）
RUN pip install --no-cache-dir "headroom-ai[proxy]"
ENV HEADROOM_TELEMETRY=off
EXPOSE 8787
# ★重要: コンテナ内は 0.0.0.0 で待ち受ける（127.0.0.1 だとホストから届かない。§2末尾参照）
CMD ["headroom", "proxy", "--host", "0.0.0.0", "--port", "8787"]
```

### `docker-compose.yml`
```yaml
services:
  headroom:
    build: .
    container_name: headroom-proxy
    ports:
      - "127.0.0.1:8787:8787"   # ホストのループバックだけに公開（LAN へは出さない）
    environment:
      - HEADROOM_TELEMETRY=off
    # 永続データ（原文DB・削減台帳・ログ）を計測を跨いで残すならコメント解除
    # volumes:
    #   - ./headroom-data:/root/.headroom
    restart: unless-stopped
    healthcheck:
      test: ["CMD", "python", "-c", "import urllib.request,sys; sys.exit(0) if urllib.request.urlopen('http://127.0.0.1:8787/health').status==200 else sys.exit(1)"]
      interval: 10s
      timeout: 5s
      retries: 5
```

### 起動 → 確認 → 使う

```bash
# 1. ビルド&バックグラウンド起動（初回は依存DLで数分）
docker compose up --build -d

# 2. 状態確認（STATUS が "Up (healthy)" になればOK）
docker compose ps

# 3. ホストから疎通確認
curl -s http://127.0.0.1:8787/health   # {"status":"healthy", ... "rust_core":"loaded"}
curl -s http://127.0.0.1:8787/stats    # 詳細統計 (JSON)

# 4. ログ追尾
docker compose logs -f headroom

# 5. 別ターミナルで、接続先を Headroom に向けて Claude Code を起動
ANTHROPIC_BASE_URL=http://127.0.0.1:8787 claude
```

### 停止

```bash
docker compose down          # 停止 & コンテナ/ネットワーク削除
docker compose stop          # 一時停止だけ（コンテナは残す）
```

### 主なエンドポイント
| パス | 用途 |
|---|---|
| `GET /health` | 健全性チェック |
| `GET /stats` | 詳細統計（圧縮率・トークン・キャッシュ） |
| `GET /stats-history` | 圧縮履歴 |
| `GET /metrics` | Prometheus メトリクス |

> ⚠️ **記事の Dockerfile との違い（ハマりどころ）**
> 記事は `CMD [... "--host", "127.0.0.1" ...]` だが、これだと **コンテナ内のループバックだけに待ち受け**てしまい、ポートマッピングしてもホストから届かない。
> 正解は **コンテナ内は `--host 0.0.0.0`**（全インターフェースで待ち受け）＋ **compose 側で `"127.0.0.1:8787:8787"`**（ホストのループバックだけに公開）。この2段構えで「ホストからは届く／LAN には出さない」を両立する。
> 補足: `headroom-ai[all]`（記事）は ModernBERT/torch 等で重い。proxy 用途なら `[proxy]` で十分軽く済む。

### 評価ウォークスルー: ちいかわアプリを作らせて測る

Headroom は「過去の古いツール出力」を圧縮する設計なので、**単発リクエストでは効果ゼロ**（→ §4）。効果を見るには、ファイルを何度も読み書きする長めのセッションを proxy 経由で回す。ここでは **「ちいかわキャラクター図鑑アプリ」を Claude Code に作らせて測る**例を示す。

**手順1: 計測をリセットして proxy 起動**
```bash
docker compose up --build -d
docker compose exec headroom headroom savings --reset    # 削減台帳をまっさらに
curl -s http://127.0.0.1:8787/stats > before.json         # 開始時点のスナップショット（任意）
```

**手順2: proxy 経由で Claude Code を起動し、ちいかわアプリを作らせる**
```bash
ANTHROPIC_BASE_URL=http://127.0.0.1:8787 claude
```
Claude に投げるプロンプト例（コピペ用）:
> ちいかわのキャラクター図鑑アプリを作って。
> - `chiikawa_data.json` にキャラ20体分のデータを持つ（名前 / よみ / 種族 / 性格 / 好きな食べ物 / 口ぐせ / 初登場話数 / 仲良し一覧 … と1体あたり10項目以上）
> - `index.html` + `app.js` + `style.css` の3ファイル構成。検索ボックス・種族フィルタ・クリックで詳細モーダルを実装
> - ブラウザで開いて動作確認し、崩れていたら直す。バグが出たら原因を調べて修正
> - 最後に使い方 `README` を書く

**なぜこの題材が評価に向くか**（＝圧縮が発火する条件を満たす）:
| 発生するトラフィック | 効く圧縮 |
|---|---|
| 20体×10項目の**大きな JSON** | SmartCrusher（統計的配列圧縮） |
| 3ファイル+の**コードを反復して読み書き** | AST（関数本体を省略）/ Read ツール出力圧縮 |
| **動作確認 → 修正ループ**で過去のツール出力が古くなる | 直近保護が外れて圧縮が発火 |

**手順3: 測る（作業が一段落したら）**
```bash
# サマリ（ホストから）
curl -s http://127.0.0.1:8787/stats | python3 -c "
import sys,json; s=json.load(sys.stdin); c=s['summary']['compression']
print('圧縮リクエスト数:', c['requests_compressed'])
print('平均圧縮率(%)   :', c['avg_compression_pct'])
print('削減トークン合計:', c['total_tokens_removed'])
print('手法別          :', s.get('compressions_by_strategy'))"

# 期間レポート & 累積の実削減
docker compose exec headroom headroom perf --hours 24
docker compose exec headroom headroom savings
```
**成功の判定**: `compressions_by_strategy` に `smart_crusher` / `kompress` / AST 系が並び、`total_tokens_removed` が積み上がっていればOK。着地は **数%〜十数%** が現実的（記事の中央値4〜5%・平均11%と整合。図鑑の JSON が大きいほど伸びる）。

---

## 3. 圧縮の計測方法（代表的なものだけ）

上のウォークスルーで使った3つが基本。`headroom` サブコマンドはコンテナ内で動くため `docker compose exec headroom headroom ...` で叩き、`/stats` はホストから `curl` でよい。

| 方法 | コマンド | 用途 |
|---|---|---|
| **A. `/stats`** | `curl -s http://127.0.0.1:8787/stats` | 今この瞬間の累積を即確認（`summary.compression`） |
| **B. `headroom perf`** | `docker compose exec headroom headroom perf --hours 24` | 期間で圧縮効果・キャッシュ率・推奨設定を集計 |
| **C. `headroom savings`** | `docker compose exec headroom headroom savings` | 永続台帳から累積の実削減を表示（`--reset` でやり直し） |

さらに厳密／詳細にやるなら:
- **A/B 比較**: compose に `--no-optimize` の baseline サービスを 8788 で立て、同じ作業を両ポートで流してトークン数を突き合わせる（最も厳密）
- **`headroom capture network-diff`**: 直接接続時と Headroom 経由のキャプチャ(JSONL)を通信レベルで差分
- **`headroom audit-reads --path ~/.claude/projects`**: 既存トランスクリプトから「削減の余地」を事前見積り（チューニング前に）
- **`headroom dashboard --no-open`**: URL を出してホストのブラウザで GUI 表示

---

## 4. 検証結果と重要な学び

| ステップ | 結果 |
|---|---|
| Docker イメージビルド（`[proxy]`） | ✅ 約 80 秒（torch 不要で軽量） |
| `docker compose up -d` | ✅ コンテナ `Up (healthy)` |
| ホストから `/health`・`/stats` | ✅ 応答 OK（`127.0.0.1:8787`, `rust_core: loaded`） |
| proxy 経由 POST（合成データ） | ✅ トラフィックは通過（`proxy_total_before_compression` 計上）|
| 実際の圧縮率 | ⚠️ 単発合成リクエストでは **0%** |

### なぜ合成テストは 0% だったか（＝ Headroom の設計思想）
Headroom は **直近ターン** や **まだ安定していないツール出力** を保護し、**本当に古くなった過去のツール出力だけ** を圧縮する安全側の設計。
そのため、以下のような単発リクエストでは圧縮が発火しない:
- 巨大 JSON を「最後のユーザーメッセージ」に置く → 直近ターン保護で対象外
- 過去ターンに置いても、単発では「ターンをまたいで安定」した実績がなく発火しない

👉 **実際の削減率を見るには、本物の Claude Code セッションを継続的に回し、ツール出力がターンをまたいで古くなっていく必要がある。** これは記事の「実運用の削減率は中央値 4〜5%・平均 11% 程度」という指摘と整合する（公式の 60〜95% は重いデータが流れた時のみ）。

### 評価の推奨フロー
1. まず `headroom audit-reads` で自分のワークロードの削減余地を把握（方法F）
2. proxy 経由で **実際に数十分〜数時間 Claude Code を使う**
3. `headroom perf` / `headroom savings` で期間集計（方法B・C）
4. 厳密に見たいなら方法D（A/B）または方法E（network-diff）

---

## 5. リスクと低減手順

Headroom は「ローカルで動く MITM プロキシに、コード・会話・認証情報を全部通す」代わりに数%のトークン削減を得るツール。便利さと引き換えのトレードオフがはっきりしているため、リスクと対策を把握してから使う。

### リスク一覧（重要度順）
| 重要度 | リスク | 内容 |
|---|---|---|
| 🔴 高 | MITM 構造 | プロンプト・コード・ツール出力・**API キー/認証トークン**が丸ごと Headroom を通過する |
| 🔴 高 | 原文のローカル残留 | 圧縮前の原文が `ccr_store.db`(SQLite) に平文で蓄積される（コンテナ内 or マウント先） |
| 🔴 高 | テレメトリ ON | デフォルトで使用状況が外部送信される |
| 🔴 高 | 外部公開事故 | ポートを `0.0.0.0:8787:8787` で公開すると認証込みの中継口が LAN に開く |
| 🟡 中 | 品質劣化 | 非可逆圧縮で細部を取りこぼし、誤答・誤編集の恐れ（`headroom_retrieve` 復元は best-effort） |
| 🟡 中 | キャッシュ逆効果 | 過去ターン書き換えでプレフィックスキャッシュが失われ、かえって割高になる場合がある |
| 🟡 中 | 削減が控えめ | 実削減は中央値 4〜5%。圧縮の CPU・レイテンシ増と天秤 |
| 🟢 低〜中 | 成熟度 | v0.28 の若い OSS。プロトコル追従が甘いと Claude Code が不安定になる恐れ |
| 🟢 低〜中 | ToS グレー | サブスク認証を第三者プロキシに通す点は規約上グレーになりうる |

### リスク低減手順

**手順1: 公開はホストのループバック限定＋テレメトリ無効（compose で担保）**
```yaml
ports:
  - "127.0.0.1:8787:8787"   # ← 先頭の 127.0.0.1 が必須。"8787:8787" は LAN に開くので厳禁
environment:
  - HEADROOM_TELEMETRY=off
```

**手順2: いきなり機密コードで使わない**
```bash
# まずダミー / 非機密の検証用リポジトリで動かし、品質影響を観察する
ANTHROPIC_BASE_URL=http://127.0.0.1:8787 claude
```

**手順3: キャッシュ課金なら逆効果を避けるモードを選ぶ**
```yaml
# Dockerfile の CMD もしくは compose の command に --mode cache を追加
command: ["headroom", "proxy", "--host", "0.0.0.0", "--port", "8787", "--mode", "cache"]
# （圧縮を最大化したいなら --mode token。課金体系に合わせて選ぶ）
```

**手順4: 常用の前に「本当に得しているか」を計測する**
```bash
docker compose exec headroom headroom perf       # 圧縮効果・キャッシュヒット率
docker compose exec headroom headroom savings    # 累積の実削減
# 削減率がプラスで、かつキャッシュを壊していないことを確認してから常用判断
```

**手順5: 使い終わったら原文 DB ごと破棄する**
```bash
docker compose down                  # コンテナ破棄（マウントしていなければ原文DBも消える）
# ホストにマウントしていた場合は: rm -rf ./headroom-data
```

> まとめ: **検証・お試しなら低リスク**。ただし **機密コードでの常用は、品質劣化とキャッシュ逆効果を手順4の計測で確認してから** にする。妥当な落としどころは「検証用マシン or 非機密プロジェクトで試す」。Docker なら原文DBがコンテナに閉じるので、ホスト直入れより残留リスクが小さいのも利点。

---

## 6. ファイル構成（この検証で生成したもの）
```
.
├── README.md            # このファイル
├── Dockerfile           # headroom-ai[proxy] を入れた proxy イメージ
├── docker-compose.yml   # 127.0.0.1:8787 に限定公開して起動
├── payload.json         # 圧縮検証用ペイロード（直近ターンに巨大JSON）
├── payload2.json        # 同上（過去ターンに巨大JSON）
└── resp*.json           # upstream 応答（ダミーキーのため 401）
```
Headroom の永続データ（ログ・SQLite・削減台帳）は **コンテナ内 `/root/.headroom/`** に置かれる。`docker compose down` で消える（ホストにマウントした場合のみ残る）。

---

## 7. 片付け（Docker / データ削除）

**手順1: コンテナを停止・削除する**
```bash
cd /Users/myano/Documents/tmp/20260701_headroom-claude
docker compose down                  # コンテナ&ネットワーク削除（原文DBもコンテナごと消える）
```

**手順2: ビルドしたイメージを削除する**
```bash
docker image rm 20260701_headroom-claude-headroom 2>/dev/null || true
# ビルドキャッシュも消すなら（他プロジェクトにも影響）: docker builder prune
```

**手順3: ホストにマウントした永続データがあれば削除する**
```bash
rm -rf ./headroom-data               # compose の volumes を有効にしていた場合のみ
```

**手順4: 作業ディレクトリの一時ファイルを削除する**
```bash
rm -f payload.json payload2.json resp.json resp2.json
# README/Dockerfile/compose を残すなら上記のみ。ディレクトリごと消すなら:
#   cd .. && rm -rf 20260701_headroom-claude
```

### 削除対象の早見表
| 対象 | 実体 | 削除コマンド |
|---|---|---|
| 稼働中コンテナ | `headroom-proxy` | `docker compose down` |
| ビルド済みイメージ | `20260701_headroom-claude-headroom` | `docker image rm ...` |
| 永続データ（マウント時のみ） | `./headroom-data/` | `rm -rf ./headroom-data` |
| 検証一時ファイル | `./payload*.json`, `./resp*.json` | `rm -f ...` |

> 一番早い片付け方: `docker compose down --rmi local; cd .. && rm -rf 20260701_headroom-claude`

---

## 付録: venv 版（Docker を使わない場合）

Docker を使わずホストで直接動かす手順。macOS の Homebrew Python は直接 `pip install` を弾くため venv を切る。

```bash
python3 -m venv .venv && source .venv/bin/activate
pip install --upgrade pip
pip install "headroom-ai[proxy]"          # base のみなら "headroom-ai"（proxy は起動不可）

export HEADROOM_TELEMETRY=off
headroom proxy --host 127.0.0.1 --port 8787   # ← ホスト直なので 127.0.0.1 が正しい

# 計測は docker compose exec 不要でそのまま:
headroom perf / headroom savings / headroom audit-reads ...
```
片付け（venv 版）:
```bash
pkill -f "headroom proxy"    # プロセス停止（.venv を消すだけでは止まらない）
rm -rf ~/.headroom .venv     # 永続データと venv を削除
pip cache remove "headroom*" 2>/dev/null || true
```
> Docker 版とバインド先が逆になる点に注意: **ホスト直は `--host 127.0.0.1`**、**コンテナ内は `--host 0.0.0.0`**。

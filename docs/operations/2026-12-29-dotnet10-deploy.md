# 公開 API を .NET 10 のイメージへ替える手順（NexusMobile #285）

状態: **2026-12-29 に本番へ適用済み**（記録は 7節）。この文書や PR のマージでは本番は変わらない（VPS のイメージは、私有 env の `PG17_EDGE_PUBLIC_API_IMAGE` を書き換えて作り直したときにだけ変わる）。

DB の移行・権限・データ・Caddy・Studio は変えない。替えるのは `public-api` のコンテナ1つだけ。判断の正本は NexusMobile [`docs/deploy-rollback.md`](https://github.com/m0o9l0v3/NexusMobile/blob/develop/docs/deploy-rollback.md) 4.1節（イメージだけの変更）・5節 L-1・6節。

## 1. 替えるイメージ

イメージ名はどちらも `ghcr.io/m0o9l0v3/nexus-public-api-pg17-private`、`linux/amd64`。

| | 今（戻し先） | 新しい |
|---|---|---|
| digest | `sha256:1e1879ba46045ad450b68544af95f8bcc4138c0d30262c35856a5d8e6199f4db` | `sha256:c8782b255ad9b02da183b462ed577805a2a517a1643ed7a24bd564781b4b446a` |
| NexusMobile の commit（revision ラベル） | `c391095550945adae191756732020137d795db0f` | `09b8ec06f4ebcffadb53cece4150d0ef74906fef` |
| ランタイム | .NET 8 | .NET 10 |
| 発行 | [run 43669099689](https://github.com/m0o9l0v3/NexusMobile/actions/runs/43669099689) | [run 52481159199](https://github.com/m0o9l0v3/NexusMobile/actions/runs/52481159199) |

- 2つの commit の間で、移行・`grant-runtime.sql`・`tools/database/Program.cs` に差は無い。public-api と Nexus.Data の差は .NET 10 への移行だけ（csproj・Dockerfile・README と、`KnownNetworks` から `KnownIPNetworks` への置き換え）
- 同じ DB で .NET 8 → 10 → 8 → 10 と入れ替えられることは、使い捨て環境で確認済み（[検証記録](https://github.com/m0o9l0v3/NexusMobile/blob/develop/docs/verification/dotnet10-2026-12-29/README.md)。GHCR のイメージではなく、同じソースのローカルビルド）
- 今の digest の commit は、発行の receipt（`source_commit`）で確かめた。[2026-11-15 の記録](2026-11-15-production-deploy.md) §3 が `f42d9da` としていたのは誤りで、`f42d9da` は workflow を動かした commit。両者の間で public-api のソースに差は無い

## 2. 影響と、行う時間

- `public-api` を作り直す間、API は短時間 502 になる。iOS は保存済みの bundle を使い続け、公開サイトは残る（サーバー状況だけ「応答なし」になりうる）。Studio は止まらない
- Studio で公開の操作をしていない時間に行う。オープンキャンパスの当日と前日は避ける
- 応答の違いは、エラー（400・404）の本文に `traceId` が増えることだけ。`/api/v2/bundle` の応答は変わらない

### スクリプトで行う場合

[`scripts/deploy-dotnet10.sh`](../../scripts/deploy-dotnet10.sh) は、3節の VPS 側の確認から 5節の VPS 側の判定までを続けて行い、期待値と違えば変更せずに止め、入れ替えた後に不合格なら 6節のとおり前のイメージへ戻す。VPS で実行する（root のパスワードはオーナーが入力する）。

```sh
sudo -H bash deploy-dotnet10.sh check      # 確認だけ
sudo -H bash deploy-dotnet10.sh apply      # 確認・適用・判定（不合格なら自動で戻す）
sudo -H bash deploy-dotnet10.sh rollback   # 後から戻す
```

作業の記録と、入れ替え前のコンテナの一覧は `/root/nexus-dotnet10/` に残る。env や接続情報の中身は表示・記録しない。

## 3. 事前確認（読み取りだけ）

Mac（NexusInfra のチェックアウトで）。bundle の版をメモする（2026-12-29 は 6）。

```sh
API=https://api.nexus-app.jp SITE_ORIGIN=https://www.nexus-app.jp sh scripts/first-bundle-http-checks.sh   # RESULT: 0 failure(s)
```

VPS（root）。**必ず Studio の compose も重ねる。** `compose.pg17-edge.yaml` だけで `up` すると、Caddy が Studio なしの設定で作り直され、`studio.nexus-app.jp` が止まる。

```sh
cd /srv/nexus-edge-pg17
set -a; . /etc/nexus/pg17-edge.env; . /etc/nexus/pg17-studio.env; set +a
DC="docker compose -p nexus-edge-pg17 -f compose.pg17-edge.yaml -f compose.pg17-studio.yaml"
OLD=ghcr.io/m0o9l0v3/nexus-public-api-pg17-private@sha256:1e1879ba46045ad450b68544af95f8bcc4138c0d30262c35856a5d8e6199f4db
sha256sum compose.pg17-edge.yaml compose.pg17-studio.yaml
$DC ps --format '{{.Service}} {{.Status}}'
[ "$PG17_EDGE_PUBLIC_API_IMAGE" = "$OLD" ] && echo ENV_OK
docker inspect -f '{{.Config.Image}} {{index .Config.Labels "org.opencontainers.image.revision"}}' $($DC ps -q public-api)
docker ps --no-trunc --format '{{.ID}} {{.Names}} {{.Image}}' > /root/before-dotnet10.txt
```

| 確認 | 期待値 |
|---|---|
| compose の SHA-256 | `83d107b9…e558`（edge）、`a03d284f…2648`（studio） |
| サービス | public-api・caddy・studio-api・studio-web の4つが healthy |
| env と動いているイメージ | `ENV_OK`。イメージが `OLD` と同じで、revision が `c3910955…` |

1つでも違えば止める。戻し先が表と違うときは、実際に動いている digest を確かめて、この文書を直してから始める。

## 4. 適用（要承認）

3節と同じシェルで続ける。貼り付けは1ブロックずつ行い、期待値を見てから次へ進む。

**4.1 取得と照合**（動いているものは変わらない）

```sh
NEW=ghcr.io/m0o9l0v3/nexus-public-api-pg17-private@sha256:c8782b255ad9b02da183b462ed577805a2a517a1643ed7a24bd564781b4b446a
docker pull "$NEW"
docker image inspect -f '{{.Os}}/{{.Architecture}} {{.Config.User}} {{index .Config.Labels "org.opencontainers.image.revision"}}' "$NEW"
```

期待値: `linux/amd64 1654 09b8ec06f4ebcffadb53cece4150d0ef74906fef`。UID が 1654 でなければ秘密ファイルを読めないので止める。

**4.2 env の書き換えと検査**（まだ動いているものは変わらない）

```sh
umask 077
$DC config --format json > /root/dotnet10-before.json
cp -p /etc/nexus/pg17-edge.env /etc/nexus/pg17-edge.env.before-dotnet10
sed -i "s|^PG17_EDGE_PUBLIC_API_IMAGE=.*|PG17_EDGE_PUBLIC_API_IMAGE=$NEW|" /etc/nexus/pg17-edge.env
set -a; . /etc/nexus/pg17-edge.env; set +a
$DC config --format json > /root/dotnet10-after.json
diff /root/dotnet10-before.json /root/dotnet10-after.json
python3 scripts/validate-pg17-studio-edge.py --resolved /root/dotnet10-after.json --env && python3 scripts/validate-pg17-edge.py --env
```

期待値: `diff` は public-api の `"image"` の1行だけ（古い digest → 新しい digest）。検査は `PG17 Studio edge checks passed` と `PG17 edge checks passed`。違えば env を控えから戻して止める（`cp -p /etc/nexus/pg17-edge.env.before-dotnet10 /etc/nexus/pg17-edge.env`）。

**4.3 入れ替え**

```sh
$DC up -d --no-deps --wait public-api
$DC ps --format '{{.Service}} {{.Status}}'
```

## 5. 判定

VPS:

```sh
A=$($DC ps -q public-api)
docker inspect -f '{{.Config.Image}} {{index .Config.Labels "org.opencontainers.image.revision"}} {{.RestartCount}}' $A
docker exec $A dotnet --list-runtimes
$DC logs --since 10m public-api | grep -cE ' (ERR|FTL)\]|Exception'
docker ps --no-trunc --format '{{.ID}} {{.Names}} {{.Image}}' | diff /root/before-dotnet10.txt -
```

Mac:

```sh
API=https://api.nexus-app.jp SITE_ORIGIN=https://www.nexus-app.jp EXPECT_VERSION=<3節でメモした版> sh scripts/first-bundle-http-checks.sh
STUDIO=https://studio.nexus-app.jp API=https://api.nexus-app.jp SITE=https://www.nexus-app.jp sh scripts/studio-edge-http-checks.sh
curl -s https://api.nexus-app.jp/api/nearby
```

| 確認 | 合格 |
|---|---|
| public-api | healthy。イメージが `NEW`、revision が `09b8ec06…`、再起動 0回。起動時に移行履歴の一致も検査されるので、healthy なら DB とも合っている |
| ランタイム | `Microsoft.AspNetCore.App 10.0.x`。8.0 が無い |
| ログ | `0` |
| ほかのコンテナ | `diff` に出るのは public-api の行だけ。PostgreSQL・Caddy・Studio は同じ ID のまま |
| 外からの確認 | スクリプトは2つとも `RESULT: 0 failure(s)`。`/api/nearby` の 400 の本文に `traceId` がある（.NET 8 には無い） |
| iOS 実機 | App Store 版で「最終確認」の日時が更新され、版が変わらない |

`/health` は DB を見ないので、200 だけで合格にしない。合格したら 7節に記録し、`/root/dotnet10-*.json` を消す。

## 6. ロールバック

次のどれかなら戻す。DB の操作は要らない。

- public-api が healthy にならない
- `/health` が応答しない、または `/api/v2/bundle` の 5xx が続く
- ログに例外が出続ける

```sh
cp -p /etc/nexus/pg17-edge.env.before-dotnet10 /etc/nexus/pg17-edge.env
set -a; . /etc/nexus/pg17-edge.env; set +a
[ "$PG17_EDGE_PUBLIC_API_IMAGE" = "$OLD" ] && echo ENV_OK
$DC up -d --no-deps --wait public-api
docker inspect -f '{{.Config.Image}} {{index .Config.Labels "org.opencontainers.image.revision"}}' $($DC ps -q public-api)
```

- シェルを開き直したときは、先に 3節の `cd`・`set -a`・`DC=`・`OLD=` をもう一度実行する
- 期待値: `ENV_OK`、イメージが `OLD`、revision が `c3910955…`。その後 5節の Mac の確認を行う（`traceId` は無くなる）
- この戻しは手順の中で判断してよく、後で理由・時刻・結果を記録する（NexusMobile `deploy-rollback.md` 9節 P-5）
- 戻し先のイメージは VPS に残す。OC（2027-03-27・28）が終わるまで `docker image prune -a` をしない

## 7. 本番の記録

2026-12-29 18:15〜18:42（JST）の間に、オーナーが VPS で `scripts/deploy-dotnet10.sh apply`（`9458c51`）を実行した。外からの確認は Claude が 18:42 に行った。

| 確認 | 結果 |
|---|---|
| 事前確認 | compose 2ファイルの SHA-256 が一致、4サービス healthy、revision `c391095`、bundle 版6 |
| 取得したイメージ | `sha256:c8782b25…446a`、`linux/amd64`、UID 1654、revision `09b8ec0` |
| 設定の差 | 公開 API のイメージだけ |
| 入れ替え | healthy まで33秒。API が実際に止まっていた時間は測っていない |
| VPS の判定 | .NET 10 で動作、約60秒後も healthy、再起動0回、ログのエラー0行、ほかのコンテナは同じ ID |
| `first-bundle-http-checks.sh` | `RESULT: 0 failure(s)`。bundle は版6のままで、SHA-256・ETag も適用前と同じ |
| `studio-edge-http-checks.sh` | `RESULT: 0 failure(s)` |
| `/api/nearby` の 400 | `traceId` あり（適用前は無し） |
| iOS 実機 | 問題なし（オーナーの回答） |

戻していない。

**起きたこと**: 1回目の実行は、事前確認で何も変えずに止まった。`/etc/nexus/pg17-studio.env` に `PG17_STUDIO_MAP_SETTINGS_DIR` が無く、compose を展開できなかったため。動いている studio-api には `/etc/nexus/pg17-studio-map-validation` が正しくマウントされていて、[2026-12-11 の記録](../studio-hosting.md)（14節）では設定済みとなっている。無くなった、または書かれなかった理由は分かっていない。スクリプトは実際のマウント元を使うように直し、env は書き換えていない。

- [x] `/etc/nexus/pg17-studio.env` に `PG17_STUDIO_MAP_SETTINGS_DIR=/etc/nexus/pg17-studio-map-validation` を足す（2026-12-29、オーナーが実行。出力は受け取っていないので、次に Studio を更新する前に `grep -c '^PG17_STUDIO_MAP_SETTINGS_DIR=' /etc/nexus/pg17-studio.env` が `1` であることを見る）
- [x] iOS 実機で bundle を取得できることを確認する（2026-12-29、オーナー）

FROM python:3.12-slim

# proxy 実行に必要な依存込みでインストール（[all] は torch 等で重いので [proxy] で十分）
RUN pip install --no-cache-dir "headroom-ai[proxy]"

# テレメトリはデフォルト ON なのでイメージ側で無効化
ENV HEADROOM_TELEMETRY=off

EXPOSE 8787

# 注意: コンテナ内では 0.0.0.0 で待ち受ける必要がある。
#   127.0.0.1 にするとコンテナのループバックのみになり、ポートマッピングしてもホストから届かない。
#   外部公開の防止は docker-compose 側の "127.0.0.1:8787:8787" で担保する。
CMD ["headroom", "proxy", "--host", "0.0.0.0", "--port", "8787"]

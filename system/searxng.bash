#!/bin/bash

URL=http://127.0.0.1:8080

if ! systemctl is-active docker.service > /dev/null; then
    echo "Docker service is not running. Starting it now..."
    sudo systemctl start docker.service
    sleep 2
fi

if ! curl -sf -o /dev/null --max-time 2 "$url"; then
    echo "Searxng is not running. Starting it now..."
    sudo docker compose -f "$HOME/searxng/docker-compose.yml" up -d || exit 1
    curl -sf -o /dev/null --retry 15 --retry-delay 1 --retry-all-errors "$url" ||
        { echo "Searxng is not responding at $url" >&2; exit 1; }
fi

firefox "$URL" &

# Образ узла. Собирается из корня репозитория, потому что узлу нужен пакет protocol.
FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PYTHONPATH=/srv:/srv/server
WORKDIR /srv

COPY server/requirements.txt server/requirements.txt
RUN pip install --no-cache-dir -r server/requirements.txt

COPY protocol protocol
COPY server server

RUN useradd --system --no-create-home --uid 10001 node
USER node
WORKDIR /srv/server
EXPOSE 8000

CMD ["uvicorn", "--factory", "app.main:app_factory", "--host", "0.0.0.0", "--port", "8000", \
     "--proxy-headers", "--forwarded-allow-ips", "*"]

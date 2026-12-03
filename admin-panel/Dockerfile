FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app.py poller.py ./
COPY static/ ./static/

# ISO 27001 Container Hardening: jalankan sebagai non-root user
RUN adduser --disabled-password --gecos "" appuser \
    && mkdir -p /app/evidence \
    && chown -R appuser:appuser /app
USER appuser

EXPOSE 3000

CMD ["uvicorn", "app:app", "--host", "0.0.0.0", "--port", "3000"]

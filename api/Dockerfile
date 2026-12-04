FROM python:3.11-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1

# Apply the latest Debian security fixes.
RUN apt-get update \
    && apt-get upgrade -y --no-install-recommends \
    && rm -rf /var/lib/apt/lists/*

# Install the app's packages, then remove pip: nothing runs it at runtime, and it vendors an
# old copy of setuptools that scanners flag (pip/_vendor/bom.cdx.json lists setuptools 70.3.0).
# setuptools is upgraded because the base image's copy lags behind its security fixes.
WORKDIR /app
COPY requirements.txt .
RUN pip install --upgrade setuptools wheel \
    && pip install -r requirements.txt \
    && pip uninstall -y pip

COPY app ./app

RUN useradd --system --uid 10001 app
USER app

# The commit this image is built from (deploy/vm/deploy.sh passes it). Declared late, so a new
# commit only rebuilds this layer. /api/health reports it as "commit".
ARG GIT_COMMIT=unknown
ENV BUILD_COMMIT=$GIT_COMMIT

EXPOSE 8000
HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --retries=3 \
    CMD python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/api/health', timeout=2)"

CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000", "--proxy-headers"]

FROM python:3.11-slim

WORKDIR /app

# Install git (needed for git+ dependencies) and uv
RUN apt-get update && apt-get install -y --no-install-recommends git && rm -rf /var/lib/apt/lists/*
RUN pip install uv==0.13.8

# Install the locked dependency set (uv.lock) first, so a build of the same
# commit gets the same package versions and this layer is cached across source edits.
COPY pyproject.toml uv.lock README.md llms.txt ./
RUN uv export --frozen --no-dev --no-emit-project --no-hashes -o /tmp/requirements.txt \
    && uv pip install --system -r /tmp/requirements.txt

# Copy all source files needed for build
COPY src/ ./src/
COPY alembic.ini ./
COPY alembic/ ./alembic/

# Install the app itself, without resolving anything
RUN uv pip install --system --no-deps .

# Expose port
EXPOSE 8000

# Health check
HEALTHCHECK --interval=30s --timeout=10s --start-period=5s --retries=3 \
    CMD python -c "import httpx; httpx.get('http://localhost:8000/api/v1/health')" || exit 1

# Start the application (migrations run as a k8s initContainer)
CMD ["uvicorn", "github_tamagotchi.main:app", "--host", "0.0.0.0", "--port", "8000", "--timeout-graceful-shutdown", "10"]

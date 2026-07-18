# ---- Stage 1: "builder" — install dependencies ----
FROM python:3.12-slim AS builder

WORKDIR /app

COPY requirements.txt .
# Install into a local target folder instead of system-wide,
# so we can cleanly copy JUST the installed packages into the next stage.
RUN pip install --no-cache-dir --target=/install -r requirements.txt


# ---- Stage 2: final image — only what's needed to RUN the app ----
FROM python:3.12-slim

WORKDIR /app

# Copy only the installed packages from the builder stage —
# none of pip's cache, build tools, or intermediate files come along.
COPY --from=builder /install /usr/local/lib/python3.12/site-packages

COPY . .

# Create a dedicated non-root user and switch to it.
# Running as root inside a container is unnecessary risk —
# if the app is ever compromised, root gives an attacker more to work with.
RUN useradd --create-home appuser
USER appuser

EXPOSE 5000

CMD ["python", "app.py"]

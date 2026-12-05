FROM python:3.11-slim

WORKDIR /app

# Force stdout/stderr flushing in real-time
ENV PYTHONUNBUFFERED=1
ENV PYTHONDONTWRITEBYTECODE=1

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY main.py .

# Use python -u (unbuffered)
CMD ["python", "-u", "main.py"]
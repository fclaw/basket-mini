from contextlib import asynccontextmanager
from curl_cffi.requests import AsyncSession
from fastapi import FastAPI, HTTPException

session: AsyncSession | None = None


@asynccontextmanager
async def lifespan(app: FastAPI):
    global session
    session = AsyncSession(impersonate="chrome124", timeout=10.0)
    yield
    await session.close()


app = FastAPI(title="fetch-proxy", lifespan=lifespan)


@app.get("/health")
async def health():
    return {"status": "ok"}


@app.get("/v1/search")
async def search(retailer: str, store_id: str, q: str, limit: int = 12):
    url = f"https://x5.ru{retailer}/api/catalog/v3/stores/{store_id}/search"
    params = {
        "mode": "delivery",
        "include_restrict": "true",
        "q": q,
        "limit": limit,
    }

    resp = await session.get(url, params=params)
    if resp.status_code != 200:
        raise HTTPException(status_code=resp.status_code, detail=resp.text[:300])

    return resp.json()

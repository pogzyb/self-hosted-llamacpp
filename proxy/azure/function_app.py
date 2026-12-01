import asyncio
import hashlib
import hmac
import ipaddress
import logging
import os
from urllib.parse import urlsplit

import azure.functions as func
from azurefunctions.extensions.http.fastapi import Request, Response, StreamingResponse
import httpx


def validate_config(api_key: str, backend_key: str, endpoint: str) -> str:
    if not api_key or not backend_key:
        raise ValueError("API_KEY and LLAMACPP_API_KEY must be set")
    if api_key == backend_key:
        raise ValueError("API_KEY and LLAMACPP_API_KEY must be different")
    if any(char in backend_key for char in " \t\r\n,"):
        raise ValueError("LLAMACPP_API_KEY must be a single key without whitespace")
    try:
        target = urlsplit(endpoint)
        hostname = target.hostname
        port = target.port
    except ValueError as exc:
        raise ValueError("LLAMACPP_ENDPOINT must be a valid origin URL") from exc
    if (
        not hostname
        or any(char.isspace() or ord(char) < 32 for char in endpoint)
        or target.username is not None
        or target.password is not None
        or target.path not in ("", "/")
        or target.query
        or target.fragment
        or (port is not None and port == 0)
    ):
        raise ValueError(
            "LLAMACPP_ENDPOINT must be an origin URL without credentials, path, query, or fragment"
        )
    if target.scheme != "https":
        try:
            loopback = ipaddress.ip_address(hostname).is_loopback
        except ValueError:
            loopback = hostname == "localhost"
        if target.scheme != "http" or not loopback:
            raise ValueError("LLAMACPP_ENDPOINT must use HTTPS except on loopback")
    try:
        return str(
            httpx.URL(endpoint).copy_with(path="", query=None, fragment=None)
        ).rstrip("/")
    except httpx.InvalidURL as exc:
        raise ValueError("LLAMACPP_ENDPOINT must be a valid origin URL") from exc


API_KEY = os.getenv("API_KEY", "")
BACKEND_KEY = os.getenv("LLAMACPP_API_KEY", "")
ENDPOINT = validate_config(API_KEY, BACKEND_KEY, os.getenv("LLAMACPP_ENDPOINT", ""))
EXPECTED_KEY = hashlib.sha256(API_KEY.encode()).digest()

app = func.FunctionApp(http_auth_level=func.AuthLevel.ANONYMOUS)

HOP_HEADERS = {
    b"connection",
    b"keep-alive",
    b"proxy-authenticate",
    b"proxy-authorization",
    b"te",
    b"trailer",
    b"transfer-encoding",
    b"upgrade",
}


def end_to_end_headers(headers: list[tuple[bytes, bytes]]) -> list[tuple[bytes, bytes]]:
    connection_headers = {
        name.strip().lower()
        for key, value in headers
        if key.lower() == b"connection"
        for name in value.split(b",")
    }
    return [
        (key, value)
        for key, value in headers
        if key.lower() not in HOP_HEADERS | connection_headers
    ]


@app.route(route="healthz", methods=["GET"])
async def healthz(req: Request) -> Response:
    return Response("OK\n", status_code=200, media_type="text/plain")


@app.route(
    route="{*path}",
    methods=["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"],
)
async def proxy(req: Request) -> Response:
    provided_key = hashlib.sha256(req.headers.get("X-API-KEY", "").encode()).digest()
    if not hmac.compare_digest(provided_key, EXPECTED_KEY):
        return Response("Unauthorized\n", status_code=401, media_type="text/plain")

    headers = [
        (key, value)
        for key, value in end_to_end_headers(list(req.headers.raw))
        if key.lower()
        not in {
            b"host",
            b"x-api-key",
            b"authorization",
            b"forwarded",
            b"x-forwarded-for",
            b"x-forwarded-host",
            b"x-forwarded-proto",
        }
    ]
    headers.append((b"authorization", b"Bearer " + BACKEND_KEY.encode()))
    raw_path = req.scope.get("raw_path") or req.url.path.encode("utf-8")
    query = req.scope.get("query_string", b"")
    url = ENDPOINT.encode("ascii") + raw_path
    if query:
        url += b"?" + query

    client = httpx.AsyncClient(timeout=None, follow_redirects=False, trust_env=False)
    try:
        upstream_request = client.build_request(
            req.method, url.decode("ascii"), headers=headers, content=req.stream()
        )
        upstream = await client.send(upstream_request, stream=True)
    except httpx.HTTPError:
        await client.aclose()
        logging.exception("inference proxy request failed")
        return Response(
            "Inference endpoint unavailable\n", status_code=502, media_type="text/plain"
        )
    except asyncio.CancelledError:
        await client.aclose()
        raise

    async def stream_response():
        try:
            async for chunk in upstream.aiter_raw():
                yield chunk
        finally:
            try:
                await upstream.aclose()
            finally:
                await client.aclose()

    response = StreamingResponse(stream_response(), status_code=upstream.status_code)
    response.raw_headers = [
        (key.lower(), value) for key, value in end_to_end_headers(upstream.headers.raw)
    ]
    return response

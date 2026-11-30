import asyncio
import os
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest.mock import patch

import azure.functions as func
from azurefunctions.extensions.http.fastapi import Request

with patch.dict(
    os.environ,
    {
        "API_KEY": "client-secret",
        "LLAMACPP_API_KEY": "backend-secret",
        "LLAMACPP_ENDPOINT": "http://localhost:1",
    },
):
    import function_app


class Backend(BaseHTTPRequestHandler):
    def do_POST(self):
        self.server.requests.append(
            (
                self.path,
                self.headers,
                self.rfile.read(int(self.headers["Content-Length"])),
            )
        )
        self.send_response(429)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(b"data: first\n\n")
        self.wfile.flush()
        if self.server.release.wait(3):
            self.wfile.write(b"data: second\n\n")
            self.wfile.flush()

    def log_message(self, format, *args):
        pass


def request(key="client-secret"):
    headers = [
        (b"x-api-key", key.encode()),
        (b"authorization", b"Bearer untrusted"),
        (b"content-length", b"16"),
        (b"connection", b"x-remove"),
        (b"x-remove", b"private"),
    ]
    scope = {
        "type": "http",
        "method": "POST",
        "scheme": "http",
        "server": ("localhost", 7071),
        "path": "/v1/chat completions",
        "raw_path": b"/v1/chat%20completions",
        "query_string": b"a=1&a=2",
        "headers": headers,
    }

    async def receive():
        return {"type": "http.request", "body": b'{"stream":false}', "more_body": False}

    return Request(scope, receive)


class ProxyTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Backend)
        self.server.requests = []
        self.server.release = threading.Event()
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        function_app.ENDPOINT = f"http://127.0.0.1:{self.server.server_port}"

    def tearDown(self):
        self.server.release.set()
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()

    async def test_healthz_is_independent_of_auth_and_backend(self):
        response = await function_app.healthz(request(""))
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.body, b"OK\n")
        self.assertEqual(self.server.requests, [])

    def test_healthz_route_is_registered(self):
        routes = [
            binding
            for function in function_app.app.get_functions()
            for binding in function.get_bindings()
            if binding.type == "httpTrigger"
        ]
        health_route = next(binding for binding in routes if binding.route == "healthz")
        self.assertEqual(health_route.methods, [func.HttpMethod.GET])

    async def test_auth_forwarding_and_streaming(self):
        for key in ("", "wrong"):
            response = await function_app.proxy(request(key))
            self.assertEqual(response.status_code, 401)
        self.assertEqual(self.server.requests, [])

        response = await function_app.proxy(request())
        self.assertEqual(response.status_code, 429)
        self.assertEqual(response.headers["content-type"], "text/event-stream")
        stream = response.body_iterator
        self.assertEqual(await asyncio.wait_for(anext(stream), 1), b"data: first\n\n")
        self.server.release.set()
        self.assertEqual(await asyncio.wait_for(anext(stream), 1), b"data: second\n\n")
        with self.assertRaises(StopAsyncIteration):
            await anext(stream)
        path, headers, body = self.server.requests[0]
        self.assertEqual(path, "/v1/chat%20completions?a=1&a=2")
        self.assertEqual(headers["Authorization"], "Bearer backend-secret")
        self.assertIsNone(headers.get("X-API-KEY"))
        self.assertIsNone(headers.get("X-Remove"))
        self.assertEqual(body, b'{"stream":false}')

    async def test_unavailable_backend(self):
        await asyncio.to_thread(self.server.shutdown)
        self.server.server_close()
        with self.assertLogs(level="ERROR"):
            response = await function_app.proxy(request())
        self.assertEqual(response.status_code, 502)

    def test_invalid_configuration(self):
        cases = [
            ("", "backend", "https://example.com"),
            ("client", "", "https://example.com"),
            ("same", "same", "https://example.com"),
            ("client", "a,b", "https://example.com"),
            ("client", "backend", "http://example.com"),
            ("client", "backend", "https://example.com/path"),
            ("client", "backend", "https://user@example.com"),
            ("client", "backend", "https://example.com:bad"),
            ("client", "backend", "https://example.com?query=1"),
        ]
        for args in cases:
            with self.subTest(args=args), self.assertRaises(ValueError):
                function_app.validate_config(*args)
        self.assertEqual(
            function_app.validate_config("client", "backend", "http://127.0.0.1:8000/"),
            "http://127.0.0.1:8000",
        )


if __name__ == "__main__":
    unittest.main()

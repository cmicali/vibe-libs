# LocalServer

The caller supplies an identity and a serial queue. Start and stop on that queue. The system handles TLS, HTTP message parsing, Bonjour, and WebSocket framing. Each HTTP connection serves one request and closes.

A response reads one piece at a time on a utility queue. A nil or short read ends the connection. The caller supplies a reader that checks the version again before returning the last piece.

The app authenticates every request and the first socket message. The upgrade callback sees the headers but receives no connection object. Never match a header to a connection by arrival order.

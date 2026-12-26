# LocalClient

Use one client for one server and one pairing attempt. A client with no token asks its caller to approve each connection's public key hash. A client with a token requires a saved pin. A key mismatch invalidates trust for the rest of that client's life.

Only an IPv4 address and a port identify the destination. Routes start with a slash. The client never follows redirects. Close the client when its session ends so both URL sessions let go of their delegate. Do not log secrets, routes, or service names.

The browser reports services and resolves them through an IPv4 connection by default. Set `prefersHostName` before browsing to receive the advertised host and port. A lookup that fails tries again while Bonjour still lists the service. Treat the advertised name and TXT record as hints only.

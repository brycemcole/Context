export default {
  async fetch(request) {
    const url = new URL(request.url);
    const headers = { "Cache-Control": "no-store", "Referrer-Policy": "no-referrer", "X-Content-Type-Options": "nosniff" };
    if (url.pathname === "/callback") {
      const destination = new URL("contextvault://tumblr-auth");
      destination.search = url.search;
      return new Response(null, { status: 302, headers: { ...headers, Location: destination.toString() } });
    }
    return new Response("Not found", { status: 404, headers });
  }
};

export default {
  async fetch(request, env) {
    const url = new URL(request.url);

    if (url.pathname === "/api/health") {
      try {
        await env.DB.prepare("SELECT 1 AS ok").first();
        const schema = await env.DB.prepare(
          "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'branches'"
        ).first();
        return Response.json({
          ok: true,
          app: "smsm-phone",
          database: "connected",
          schema: schema ? "ready" : "pending"
        }, { headers: { "Cache-Control": "no-store" } });
      } catch (error) {
        return Response.json({
          ok: false,
          app: "smsm-phone",
          database: "unavailable",
          error: "Database connection failed"
        }, { status: 503, headers: { "Cache-Control": "no-store" } });
      }
    }

    return env.ASSETS.fetch(request);
  }
};

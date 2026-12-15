// Direct visitors to the Mac storage app. Retired API requests must return 410, even for old clients.
export default {
  fetch(request) {
    const url = new URL(request.url);
    if (url.hostname === "api.mutx.dev") {
      return Response.json(
        { error: "gone", message: "This endpoint is retired. Find MUTX for Mac storage and cleanup at https://mutx.dev" },
        { status: 410, headers: { "cache-control": "public, max-age=3600" } });
    }
    return Response.redirect("https://mutx.dev/", 301);
  },
};

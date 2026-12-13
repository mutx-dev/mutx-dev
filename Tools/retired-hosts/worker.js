// The MUTX control plane's app and API hosts are retired. The app host sends people to the
// Mac app's site; the API answers 410 so old clients fail with a reason instead of a bare 404.
export default {
  fetch(request) {
    const url = new URL(request.url);
    if (url.hostname === "api.mutx.dev") {
      return Response.json(
        { error: "gone", message: "The MUTX control plane API is retired. MUTX is now a Mac app: https://mutx.dev" },
        { status: 410, headers: { "cache-control": "public, max-age=3600" } });
    }
    return Response.redirect("https://mutx.dev/", 301);
  },
};

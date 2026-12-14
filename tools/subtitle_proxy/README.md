# HyperDownload Free Subtitle Proxy (Cloudflare Worker)

A zero-cost serverless proxy that protects your API keys so you never ship secrets inside the Flutter desktop or Android app, while enforcing a 15-minute video duration cap for built-in Free Mode.

## Free Requirements (No Credit Card Needed)

1. Free **Cloudflare** account (`100,000` requests/day free).
2. Free **Groq** API key from [console.groq.com](https://console.groq.com) (`whisper-large-v3` + fallback LLM).
3. Optional free **Gemini** API key from [aistudio.google.com](https://aistudio.google.com) (`gemini-3.5-flash-lite` for Arabic translation).

## Deploy in 4 Commands

```bash
cd tools/subtitle_proxy
npx wrangler login
npx wrangler secret put GROQ_API_KEY
npx wrangler secret put GEMINI_API_KEY
npx wrangler deploy
```

After `wrangler deploy`, pass your `https://hyperdownload-subtitle-proxy.<your-subdomain>.workers.dev` URL at release build time or via the environment variable (so end users never see a proxy URL field in Settings):
- Release build: `--dart-define=HYPERDL_SUBTITLE_PROXY_URL=https://hyperdownload-subtitle-proxy.<your-subdomain>.workers.dev`
- Local runtime: `HYPERDL_SUBTITLE_PROXY_URL` environment variable

Users who enable **Use My Own Keys** in Subtitle Settings bypass the proxy and the 15-minute limit completely.

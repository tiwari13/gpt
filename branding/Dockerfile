FROM ghcr.io/open-webui/open-webui:cuda

# Remove the hardcoded " (Open WebUI)" suffix Open WebUI appends to any
# custom WEBUI_NAME - otherwise the branding always reads "FDSGPT (Open WebUI)".
RUN sed -i "/^if WEBUI_NAME != 'Open WebUI':/,+1d" /app/backend/open_webui/env.py

# Static <title> shown before the JS app hydrates and sets it from config.
RUN sed -i 's|<title>Open WebUI</title>|<title>FDSGPT</title>|' /app/build/index.html

# open_webui/config.py wipes backend/open_webui/static/* on every boot and
# re-copies everything from build/static/ - so the real source of truth for
# static assets is build/static, not backend/open_webui/static.
COPY custom.css /app/build/static/custom.css
COPY site.webmanifest /app/build/static/site.webmanifest
COPY logo.png /app/build/static/logo.png
COPY favicon.png /app/build/static/favicon.png
COPY favicon-96x96.png /app/build/static/favicon-96x96.png
COPY favicon.ico /app/build/static/favicon.ico
COPY isro_logo.svg /app/build/static/favicon.svg
COPY apple-touch-icon.png /app/build/static/apple-touch-icon.png
COPY splash.png /app/build/static/splash.png
COPY splash-dark.png /app/build/static/splash-dark.png
COPY web-app-manifest-192x192.png /app/build/static/web-app-manifest-192x192.png
COPY web-app-manifest-512x512.png /app/build/static/web-app-manifest-512x512.png

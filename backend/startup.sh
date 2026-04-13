#!/usr/bin/env bash
# Azure App Service startup command
gunicorn -w 4 -k uvicorn.workers.UvicornWorker app.main:app

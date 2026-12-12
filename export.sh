#!/bin/bash

if [ -f .env ]; then
   while IFS= read -r line; do
       case "$line" in ''|\#*) continue;; esac
       export "$line"
   done < .env
   echo "Environment variables from .env file have been exported."
else
   echo "Error: no .env file found. Copy .env.example to .env and fill it in, or export the variables in your shell."
fi

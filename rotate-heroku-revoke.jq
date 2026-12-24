# Print the ID of every "bulkhead" Heroku authorization except the
# newest one, by created_at (not description: rotating with the same
# VM lock reuses the description). ci.sh tests this file; it holds no
# single quotes, since rotate-heroku-key.sh prints it inside the jq
# program of the recipe it shows.
[.[] | select(.description | startswith("bulkhead"))]
| sort_by(.created_at) | reverse | .[1:] | .[] | .id
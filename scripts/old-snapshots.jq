# IDs of the images created before $cutoff (Unix time). Used by scripts/deploy.sh (CHW-95).
# hcloud prints "created" as RFC 3339, with or without fractions, with Z or +00:00.
.[]
| select((.created | sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601) < $cutoff)
| .id

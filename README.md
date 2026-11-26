# pillowfort-grab

Draft ArchiveTeam grab for [Pillowfort](https://www.pillowfort.social/), which closes on 4 December 2026. IRC: #toothfairy on hackint.

Based on `weebly-grab`. Not yet reviewed by ArchiveTeam admins.

## Items

`post:ID` (IDs 1 – ~8,510,373), tracker multi-item size 100.

Per post:
- `/posts/ID` and `/posts/ID/json/`
- `/posts/ID/comments?pageNum=N`, `/likes?p=N`, `/reblogs?p=N` until the list is empty (skipped if the post JSON count is 0)
- media and avatars on `img3.pillowfort.social`, avatar frames under `/assets/avatar_frames/`

Discovered `user:NAME`, `community:ID` and `post:ID` items plus outlinks are backfed (keys still `TODO`).

## Site behaviour

- Missing/deleted post: **422** with an HTML page titled `(404)` — kept, not retried.
- Private post: page **200** "Wrong Permission", `/json/` **404** — kept, not retried.
- Server rejects TLS 1.3-only connections.
- 50 consecutive recent IDs: 71 s, no 429s, ~36 MB WARC.

## Local test (no tracker, no upload, no backfeed)

```
docker run --rm -it -v "%cd%:/grab" -w /grab --entrypoint bash atdr.meo.ws/archiveteam/grab-base:nss test.sh post:8413273 post:1
```

(`%cd%` is Windows cmd; use `$PWD` on Linux.) Output goes to `data/test-<timestamp>/`.

## Open questions

- Community page URL format (JSON only has `community_id`).
- User profile item type.
- Tracker ID, backfeed keys, rate limits at scale.

# Saved Torrents That Cannot Be Loaded

## What Was Wrong

At a start, varuna dropped a saved torrent from the list and wrote one line to the log. The reasons were:

| Reason | Now |
|---|---|
| The metainfo or magnet link does not parse, for example because the rules became stricter | shown with the name of the error |
| The metainfo is missing or empty | shown |
| The metainfo has another info-hash | shown |
| A saved field has the wrong type or value: name, save path, state, priorities, limits, category, tags, trackers and others | shown, and the message names the field |
| SQLite cannot read the rows | shown with the name of the error |
| A move that did not end cannot be repeated, for example because its target is not absolute | the torrent is loaded, and shows the error |
| The daemon cannot set up its trackers for it | shown |
| Not enough memory to show it | dropped, with a line in the log |
| The info-hash in the row does not have 20 bytes | dropped, with a line in the log, because the API has no name for it |

The rows stay in the database in all cases.

## What Changed

- `TorrentSession.is_unloadable`: a session that only shows the torrent. It is in the state `error`, which the rest of the daemon leaves alone, and it saves nothing because `stored` is false.
- `TorrentRestorer.describeUnloadable` makes it, on the thread of the restorer. `TorrentStore.loadRemains` reads what is readable.
- If the metainfo is valid and has the right hash, the session has it. Its files and size are then in the API, and `deleteFiles` works as usual. If not, `deleteFiles` deletes nothing, and the log names the folder.
- `SessionManager.getLoaded`: everything that starts or changes a torrent goes through it, and gets `error.TorrentUnloadable`.

## What Was Learned

SQLite turns a number into text in a TEXT column. A test that meant to damage `move_target` made a valid relative path of it, and so found the lost torrent whose move cannot be repeated.

## Remaining Issues

- Files of torrents that were removed earlier, and that a kill left behind, stay as long as an unloadable torrent is there. It might own them.
- When the user removes a category or a tag, it goes from the rows of an unloadable torrent, too.
- The API says only in the log that files stayed. `torrents/delete` has no place for it.

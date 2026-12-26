---
author: githubsync.koplugin
source: Sample content
tldr: A finished book leaves the active folder only after its highlights are backed up and a copy is safely in the archive.
---

# What Happens When You Finish a Book

Finishing something should tidy it away without putting your notes at risk. The plugin treats a book as finished when KOReader marks it complete, or when your progress passes the threshold you set.

## The order matters

![Back up highlights, copy to the archive, delete from epubs, then remove the local copy](http://127.0.0.1:8765/archive-order.png)

Each step waits for the one before it. If a backup or an upload fails, the book stays where it is and the next sync tries again. The local copy is the last thing to go, and only after the remote delete has succeeded.

## When a book disappears from GitHub

The folder on GitHub is also the list of what belongs on the device. If you remove a book there, the plugin backs up its highlights and notes before removing the local copy. An error from the API is never read as an empty folder.

## Keeping books around

If you would rather keep finished books on the reader, turn off Archive finished books in the settings.

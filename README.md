# magit-submodule-cache.el

Speeds up `magit-list-submodules` by pre-building a parallel cache before the list is rendered.

Each column function in Magit's submodule list spawns a git subprocess serially for every submodule.
With 100+ submodules this takes 10–15 seconds in Emacs.
This library collects all data in parallel (up to 16 concurrent processes) and caches it,
reducing that to under 1 second.

## Requirements

- Emacs 27.1+
- [magit](https://github.com/magit/magit)
- `jq`
- `bash`

## Usage

```elisp
(require 'magit-submodule-cache)
(magit-submodule-cache-setup)
```

## How it works

- Advises `magit-submodule-list-refresh` to build the cache before rendering
- Each submodule runs one `bash` process that collects version, branch, ahead/behind counts,
  branch count, and stash count — then outputs JSON via `jq`
- Each `magit-repolist-column-*` function is wrapped with a cache-first `:around` advice;
  falls back to the original function on cache miss

## License

GPL-3.0-or-later (same as [magit](https://github.com/magit/magit))

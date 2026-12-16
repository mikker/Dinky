# Agents

## Remotes

dinky lives in two places, and both get every push:

- `origin`: GitHub, [mikker/Dinky](https://github.com/mikker/Dinky). Releases, the Homebrew tap and the manual come from here.
- `reforge`: Reforge, [mikker/dinky](https://git.reforge.build/mikker/dinky).

Push `main` to both:

```sh
git push origin main && git push reforge main
```

Plain fast-forward pushes only, never force. If one push is rejected, fetch, rebase onto that remote's `main` and push both again so they stay identical.

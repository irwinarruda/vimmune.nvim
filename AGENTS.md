# Working on vimmune.nvim

## Commits

Use [Conventional Commits](https://www.conventionalcommits.org) for every commit
and every pull request title: `type: what changes, in the imperative`.

- Types: `feat`, `fix`, `docs`, `test`, `refactor`, `perf`, `chore`. A scope is
  optional: `fix(picker): …`.
- A change that can break someone's setup gets a `!` (`feat!: …`) and a
  `BREAKING CHANGE:` footer that says what to do about it.
- Merge pull requests with a rebase, so these commits are what `main` shows.

## Tests

Run both before you push, on a Neovim you support (0.10 or newer):

```sh
nvim --clean --headless -l tests/run.lua
nvim --clean --headless -l tests/e2e.lua
```

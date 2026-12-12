# Program recognition

The program table and matching logic in `herdrel-programs.el` are adapted from
[Herdr App](https://github.com/herdrdev/herdr-app/tree/3b155aa71d8945d8fc3c5fbeb2be9ac711ce7885)
under [Apache 2.0](LICENSE-herdr-app). Herdrel uses the names, aliases,
shells and interpreters from `defaults/programs.json`.
It omits launch commands, icons and colors and implements matching in Emacs Lisp.

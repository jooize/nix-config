{ ... }:
{
  # The Nix consumer of pinned's record: deploy, upgrade, add. Same users
  # as security.pinned -- a round pinnix drives runs pinned's ceremonies as
  # root on their behalf. Declarative gid, next free in the hidden service
  # range after 401 _jooize-pinned, 402 _pinned-clones (pinned's old clone
  # group, deleted by hand 2026-09-17 after pinned 0.24.0 stopped declaring
  # it), 403 _jooize-lock. The hook account _pinnix-hooks and its group
  # take 405 (free as both a uid and a gid, checked 2026-12-07); the module
  # declares it whenever pinnix is enabled, so the id is never freed.
  security.pinnix = {
    enable = true;
    users = [ "jooize" ];
    gids = {
      "_pinnix-clones" = 404;
      "_pinnix-hooks" = 405;
    };
    uids = {
      "_pinnix-hooks" = 405;
    };
  };
}

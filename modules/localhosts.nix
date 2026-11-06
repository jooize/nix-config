{ ... }:
{
  # What this Mac serves and what the LAN can reach (~/Projects/localhosts).
  # Its module installs localhosts, its mDNS daemon, colima and the docker
  # client into this account's per-user profile.
  programs.localhosts = {
    enable = true;
    user = "jooize";
  };
}

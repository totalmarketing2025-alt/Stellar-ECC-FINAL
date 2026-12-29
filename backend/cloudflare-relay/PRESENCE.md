# Authenticated presence

Deploy Directory, then Relay, then distribute updated Stellar and Moderator clients. Both clients tolerate older servers. No secret or migration commands are needed beyond the existing bindings. Tables are initialized by ModerationRoom. Test with Node 22.13+ using node --test tests/*.test.mjs in each backend.

The updated Stellar app provides its platform and version during relay authentication. The relay enables minute keepalives only after Directory verification. A private Durable Object request records server time and a socket ID. No message contents, recipients, call IDs, IPs or push tokens are added to analytics. The new metadata is exposed only through existing administrator authorization. Platform and version are self-reported. Set STELLAR_VERSION via --dart-define for a different release and update the build comparison when promoting a release.

Presence is scoped to the current registration and expires from analytics after 30 days. The hourly maintenance job compacts old sockets. Deletion clears presence. Activity logs retain successful admin action categories for 30 days. Client counters are best effort and summed by minute for 24 hours. They are not suitable for billing. Update the product privacy notice before rollout to describe presence, platform, version and operational statistics.

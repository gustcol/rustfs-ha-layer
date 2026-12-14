# Optional derived image: the official RustFS 1.0.7 image with the Alpine packages brought to their current fixed
# versions. The RustFS binary, its entrypoint script and every setting of the image stay as they are;
# scripts/consumer/build-patched.sh builds it, proves the binary is byte for byte the same, and scans the result.
# Build it on a server, never push it to a registry, and rebuild on every upstream release and every Alpine fix.
FROM rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c

LABEL io.rustfs-ha.patched.base="rustfs/rustfs:1.0.7@sha256:69bd3c4d8d79b74723bfd68c9fbd9085155d4d4b44a5a136d87502f3075cc68c" \
      io.rustfs-ha.patched.change="apk upgrade of the Alpine packages only; /usr/bin/rustfs is unchanged"

USER root
RUN apk upgrade --no-cache

# Restate what the base image sets (read with docker inspect): user, entrypoint, command.
USER rustfs
ENTRYPOINT ["/etc/rustfs/entrypoint.sh"]
CMD ["rustfs"]

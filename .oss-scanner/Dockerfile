# Build environment for Anthropic's OSS Scanner: https://github.com/anthropics/oss-scanner
# The scanner builds this file with network access, then works in the image offline.
FROM python:3.13-bookworm

# The Zig project publishes the toolchain to PyPI. Update the version and the
# hashes (x86_64, aarch64) together with `minimum_zig_version`.
RUN printf '%s\n' \
      'ziglang==0.17.1 \' \
      '  --hash=sha256:ea6cc5d87b033cf0aedfbc8f9549a908cae6c50ac31f1698188fa48a74524b54 \' \
      '  --hash=sha256:b7c5f02fccd40f89b999ee16a1f5ddced56e6182370f8affe494bcf8a28cf07e' \
      > /tmp/zig.txt \
    && pip install --no-cache-dir --require-hashes -r /tmp/zig.txt \
    && ln -s "$(python3 -c 'import ziglang; print(ziglang.__path__[0])')/zig" /usr/local/bin/zig \
    && rm /tmp/zig.txt

# The scanner expects the checkout at /src.
COPY . /src
WORKDIR /src

# Build and run the tests. This also fills Zig’s cache for offline rebuilds.
RUN zig build test --summary all || echo "WARNING: the tests reported failures"

# The demos that exercise the most of the library. Each installs an executable
# named `bootstrap`, so each gets its own prefix. `debug` keeps the safety
# checks, `fast` is what users deploy.
RUN for demo in echo stream url_buffer url_stream; do \
      zig build "demo:$demo" --prefix "/opt/demos/debug/$demo" || exit 1; \
      zig build "demo:$demo" --release --prefix "/opt/demos/fast/$demo" || exit 1; \
    done

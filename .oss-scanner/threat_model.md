# Threat model

## What this project does

A library that lets a Zig program run as an AWS Lambda function. The program
links the library and hands it a handler function. The library then runs the
event loop: it asks the Lambda Runtime API for the next event over HTTP, calls
the handler, and posts the result back. It can also stream a response.

One process serves many invocations, one after the other. It holds the
credentials of the function’s execution role in its environment.

## Where untrusted input enters

- **The event payload.** With `lambda.handle` and its variants it reaches the
  handler as raw bytes. Anyone who may invoke the function controls it.
- **Events of other services**, parsed by the rest of `src/event/`. The bodies of
  queue messages, the keys of S3 objects, and the items of a DynamoDB table are
  often the input of a stranger that another program passed on. AWS builds the
  JSON around them.
- **Lambda function URLs**, parsed by `src/event/url.zig` and
  `src/utils/json.zig`. Function URLs may be public, so an anonymous client on
  the internet controls the path, the query, the headers, the cookies, and the
  body. AWS builds the JSON around them: the document is well formed, but every
  string inside it is hostile.
- **Invocation headers** that a caller can influence: the client context, the
  Cognito identity, and the X-Ray trace. See `InvocationEvent.parse` in
  `src/runtime/api.zig`.

## What is trusted

- The Lambda service: the Runtime API, the metadata API, and the environment
  variables it sets. An attacker who controls those already owns the function.
- The function’s own code. It may still pass on untrusted data, so
  `url.encodeResponse` and `url.openStream` must encode the header, cookie,
  and body values they are given.

## Components that matter most and least

- Most: `src/event/`, `src/utils/json.zig`, and `src/utils/KeyVal.zig`, which
  parse untrusted data. Then `src/runtime/` and `src/utils/Http.zig`, which
  keep invocations apart and own their memory.
- Less: `build.zig` and `build/`. They run on the developer’s machine, on the
  developer’s own files.
- Out of scope: `demo/`, other than as a way to reach the library, and
  `src/debug/` and `src/testing.zig`, which only tests use. Bugs in Zig’s standard library are
  out of scope too, unless the library uses it incorrectly.

## How to exercise it

- `zig build test` runs the unit tests and works offline.
- `src/debug/Tester.zig` is an in-process fake of the Runtime API. The tests in
  `src/debug/runtime_test.zig` drive the real event loop through it. A test in
  that style is the best reproducer.
- `/opt/demos/{debug,fast}/<demo>/bin/bootstrap` are the built demos: `echo`,
  `stream`, `url_buffer`, and `url_stream`. The last two parse function URL
  events. A demo needs `AWS_LAMBDA_RUNTIME_API=<host>:<port>` to point at a
  server that speaks the Runtime API.
- Check a finding in both builds. Users deploy with `zig build --release`, which
  picks the `fast` mode and removes Zig’s safety checks. A panic in a `debug`
  build can be memory corruption in production.

## How to rate severity

- **Critical:** an anonymous client of a function URL can run code or read the
  process’s memory or credentials.
- **High:** any other memory corruption that untrusted input can reach,
  including undefined behavior that only a `fast` build shows. Data of one
  invocation that leaks into another. A response sent for the wrong invocation.
- **Medium:** untrusted input that breaks out of its place in a response, such as
  an injected header or cookie. A parsed request that differs from the real one
  in a way that could fool a handler’s access check. A single small request that
  hangs the function or uses memory out of proportion to its size.
- **Low:** a request that only makes its own invocation fail, or crashes the
  process. Lambda starts a new one, and no other request is running in it.

## What not to report

- `demo:debug` and `demo:echo` return the environment and the event on purpose.
- `stream.openPrint` writes the prelude as is. Its documentation says that the
  caller must format it.
- The library does not limit the size of a payload, because Lambda does.
- The library speaks plain HTTP to the Runtime API, because Lambda offers only
  that, on a local address.

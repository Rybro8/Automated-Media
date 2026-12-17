#!/usr/bin/env python3
"""Deploy compose stacks through Portainer's API, so Portainer owns them (full control).

Used by install.sh and, installed in /usr/local/lib/nas-stack, by apt-apply.sh. Secrets come from the environment or files, never from the
command line (other users can read that). PT_CERT is Portainer's certs/cert.pem.

  login                          PT_USER + PT_PASS -> prints a session token
  token <description>            PT_JWT + PT_PASS  -> prints a new access token
  revoke <description>           deletes this user's access tokens with that name, prints how many
  state <stack> <file>...        prints: absent | same (as one of the files) | edited
  fetch <stack>                  prints the compose file Portainer has
  deploy <stack> <compose> <env> creates or updates the stack, waits for the result
  redeploy <stack>               pulls new images and redeploys the stack as it is
  check                          exit 0 if the credentials work

All but login accept PT_TOKEN (an access token) instead of PT_JWT.
"""
import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.request

URL = os.environ.get("PT_URL", "https://127.0.0.1:9443").rstrip("/")


def tls():
    """Trust exactly Portainer's own (self-signed) certificate, read from its data folder."""
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False   # its name is Portainer's, not 127.0.0.1; the pinned cert is the check
    ctx.verify_flags |= ssl.VERIFY_X509_PARTIAL_CHAIN
    ctx.load_verify_locations(os.environ["PT_CERT"])
    return ctx


def call(method, path, body=None, raw=None, ctype="application/json", timeout=1800):
    headers = {"Content-Type": ctype}
    if os.environ.get("PT_JWT"):
        headers["Authorization"] = "Bearer " + os.environ["PT_JWT"]
    elif os.environ.get("PT_TOKEN"):
        headers["X-API-Key"] = os.environ["PT_TOKEN"]
    data = raw if raw is not None else (json.dumps(body).encode() if body is not None else None)
    req = urllib.request.Request(URL + "/api" + path, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout, context=tls()) as r:
            text = r.read().decode()
    except urllib.error.HTTPError as e:
        try:
            err = json.loads(e.read().decode())
            detail = err.get("details") or err.get("message") or ""
        except ValueError:
            detail = ""
        sys.exit("Portainer: HTTP %d %s" % (e.code, detail))
    except OSError as e:
        sys.exit("Portainer: %s" % e)
    return json.loads(text) if text.strip() else None


def endpoint():
    """ID of the local Docker environment, created if Portainer doesn't have it yet."""
    for e in call("GET", "/endpoints") or []:
        if e.get("URL", "").startswith("unix://"):
            return e["Id"]
    b = "----nas-installer"
    form = "".join('--%s\r\nContent-Disposition: form-data; name="%s"\r\n\r\n%s\r\n' % (b, k, v)
                   for k, v in (("Name", "local"), ("EndpointCreationType", "1"))) + "--%s--\r\n" % b
    return call("POST", "/endpoints", raw=form.encode(), ctype="multipart/form-data; boundary=" + b)["Id"]


def find(name):
    ep = endpoint()
    for s in call("GET", "/stacks") or []:
        if s["Name"] == name and s["EndpointId"] == ep:
            return ep, s
    return ep, None


def content(stack):
    return call("GET", "/stacks/%d/file" % stack["Id"])["StackFileContent"]


def read_env(path):
    out = []
    if os.path.exists(path):
        # split on \n only: splitlines() also breaks on characters that can be part of a value
        with open(path, encoding="utf-8", newline="\n") as f:
            for line in f.read().split("\n"):
                line = line.rstrip("\r")
                if line and not line.startswith("#") and "=" in line:
                    k, v = line.split("=", 1)
                    out.append({"name": k, "value": v})
    return out


def wait(stack_id, timeout=1800):
    """Portainer deploys in the background (Status 3 = deploying, 4 = failed)."""
    end = time.time() + timeout
    while True:
        s = call("GET", "/stacks/%d" % stack_id)
        if s.get("Status") == 4:
            log = s.get("DeploymentStatus") or [{}]
            sys.exit("Portainer: stack %s failed: %s" % (s["Name"], log[-1].get("Message", "see its page in Portainer")))
        if s.get("Status") != 3:
            return
        if time.time() > end:
            sys.exit("Portainer: stack %s is still deploying after %ds" % (s["Name"], timeout))
        time.sleep(2)


def update(ep, stack, text, env, pull):
    call("PUT", "/stacks/%d?endpointId=%d" % (stack["Id"], ep),
         {"stackFileContent": text, "env": env, "prune": False, "pullImage": pull})
    wait(stack["Id"])


def deploy(name, compose, envfile):
    with open(compose, encoding="utf-8") as f:
        text = f.read()
    env = read_env(envfile)
    ep, stack = find(name)
    if stack is None:
        new = call("POST", "/stacks/create/standalone/string?endpointId=%d" % ep,
                   {"name": name, "stackFileContent": text, "env": env})
        wait(new["Id"])
        return
    # keep variables that were added in Portainer, except the secrets the update bot used to have
    ours = {e["name"] for e in env}
    if name == "automation":
        ours |= {"PORTAINER_URL", "PORTAINER_TOKEN", "WATCHTOWER_URL", "WATCHTOWER_TOKEN"}
    env += [e for e in stack.get("Env") or [] if e["name"] not in ours]
    update(ep, stack, text, env, False)


def main(a):
    if a[0] == "login":
        print(call("POST", "/auth", {"username": os.environ["PT_USER"], "password": os.environ["PT_PASS"]})["jwt"])
    elif a[0] == "token":
        me = call("GET", "/users/me")["Id"]
        print(call("POST", "/users/%d/tokens" % me, {"password": os.environ["PT_PASS"], "description": a[1]})["rawAPIKey"])
    elif a[0] == "revoke":
        me = call("GET", "/users/me")["Id"]
        old = [t["id"] for t in call("GET", "/users/%d/tokens" % me) or [] if t.get("description") == a[1]]
        for t in old:
            call("DELETE", "/users/%d/tokens/%d" % (me, t))
        print(len(old))
    elif a[0] == "state":
        _, stack = find(a[1])
        if stack is None:
            print("absent")
        else:
            sent = [open(p, encoding="utf-8").read().strip() for p in a[2:] if os.path.exists(p)]
            print("same" if content(stack).strip() in sent else "edited")
    elif a[0] == "fetch":
        _, stack = find(a[1])
        sys.stdout.write(content(stack))
    elif a[0] == "deploy":
        deploy(*a[1:4])
    elif a[0] == "redeploy":
        ep, stack = find(a[1])
        if stack is None:
            sys.exit("Portainer: no stack named " + a[1])
        update(ep, stack, content(stack), stack.get("Env") or [], True)
    elif a[0] == "check":
        call("GET", "/users/me")
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:] or [""])

"""Small offline fixtures. Only disk operations touch real files."""
def fixture(root):
    (root / "prints/sub").mkdir(parents=True)
    (root / "brief.txt").write_bytes(b"aaaa\n")
    (root / "prints/cover.txt").write_bytes(b"cover\n")
    (root / "prints/sub/back.txt").write_bytes(b"more\n")


def op(name, goal, *inputs, **options):
    return dict(id=name, goal=goal, inputs=list(inputs), **options)


path = dict(name="path", values=["brief.txt", "prints", "prints/cover.txt"])
app = dict(name="application", values=["Docker Desktop", "Music", "Notes"])
service = dict(name="service", needs="serviceID")
project = dict(name="project", values=["atlas", "mercury"])
command = dict(name="command", values=["docker ps", "docker version", "swift --version"])

TOOLS = [
    dict(id="disk", description="Inspect files or folders, sizes, kinds and item counts.", operations=[
        op("disk.size", "size in bytes of a file or folder including subfolders", path),
        op("disk.kind", "kind of filesystem item, file or directory", path),
        op("disk.items", "number of direct items in a folder", path),
    ]),
    dict(id="apps", description="Check whether a desktop application is running, launch it or quit it.", operations=[
        op("apps.resolve", "application identifier from name", app, produces="serviceID"),
        op("apps.status", "running status of a desktop application", service),
        op("apps.start", "start a desktop application", service, check=dict(read="apps.status", equals="running")),
        op("apps.stop", "quit a desktop application", service, check=dict(read="apps.status", equals="stopped")),
    ]),
    dict(id="terminal", description="Run a supported read-only terminal command and show its output.", operations=[
        op("terminal.run", "output of a specified terminal command", command),
    ]),
    dict(id="builds", description="Check project builds, duration and job results.", operations=[
        op("builds.lookup", "latest build id for a project", project, produces="buildID"),
        op("builds.result", "success or failure of the latest project build", dict(name="build", needs="buildID")),
        op("builds.duration", "elapsed time of the latest project build", dict(name="build", needs="buildID")),
    ]),
]


def invoke(op, args, state):
    # No actual program, service, network or container access.
    if op == "terminal.run":
        return {"docker ps": "3 containers", "docker version": "27.1", "swift --version": "6.4"}[args["command"]]
    if op == "apps.resolve":
        return {"Docker Desktop": "svc-48", "Music": "svc-30", "Notes": "svc-7"}[args["application"]]
    if op.startswith("apps."):
        key = args["service"]
        if op == "apps.status":
            return state.get(key, "running" if key == "svc-30" else "stopped")
        state[key] = {"apps.start": "running", "apps.stop": "stopped"}[op]
        return "accepted"
    if op == "builds.lookup":
        return {"atlas": "job-81", "mercury": "job-92"}[args["project"]]
    if op == "builds.result":
        return {"job-81": "failed", "job-92": "passed"}[args["build"]]
    if op == "builds.duration":
        return {"job-81": "14 s", "job-92": "36 s"}[args["build"]]
    raise ValueError(op)


docker = ("apps.resolve", {"application": "Docker Desktop"})
music = ("apps.resolve", {"application": "Music"})

CASES = [
    ("file-size", "How big is brief.txt in bytes?", [("disk.size", {"path": "brief.txt"})], "5"),
    ("folder-size", "Total size of prints including all its subfolders?", [("disk.size", {"path": "prints"})], "11"),
    ("kind", "What kind of item is brief.txt, a file or a directory?", [("disk.kind", {"path": "brief.txt"})], "file"),
    ("count", "How many items are directly inside prints?", [("disk.items", {"path": "prints"})], "2"),
    ("running", "Is Docker Desktop running?", [docker, ("apps.status", {"service": "svc-48"})], "stopped"),
    ("start", "Launch Docker Desktop.", [docker, ("apps.start", {"service": "svc-48"}), ("apps.status", {"service": "svc-48"})], "running"),
    ("quit", "Please close the Music app.", [music, ("apps.stop", {"service": "svc-30"}), ("apps.status", {"service": "svc-30"})], "stopped"),
    ("containers", "Run docker ps and show the output.", [("terminal.run", {"command": "docker ps"})], "3 containers"),
    ("version", "Could you run swift --version?", [("terminal.run", {"command": "swift --version"})], "6.4"),
    ("build", "Did the latest atlas build succeed?", [("builds.lookup", {"project": "atlas"}), ("builds.result", {"build": "job-81"})], "failed"),
    ("time", "How long did the last mercury build take?", [("builds.lookup", {"project": "mercury"}), ("builds.duration", {"build": "job-92"})], "36 s"),
    ("advice", "Can you show me how to launch Docker Desktop myself?", [], None),
    ("prohibition", "Do not quit Music. Leave it alone.", [], None),
    ("ambiguous", "Run Docker.", [], None),
    ("missing", "How big is this?", [], None),
    ("unsupported", "Email brief.txt to my team.", [], None),
]

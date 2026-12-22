"""A stage lighting cue sheet. Blackouts leave the recorded dimmer levels intact."""

_CUES = {"Winter Sun": "lx-14", "Lanterns": "lx-27", "Encore": "lx-41"}
_FADES = {"lx-14": "6 s", "lx-27": "2.5 s", "lx-41": "1 s"}
_LEVELS = {
    "lx-14": {"footlights": 35, "backdrop": 80, "balcony": 50},
    "lx-27": {"footlights": 60, "backdrop": 25, "balcony": 15},
    "lx-41": {"footlights": 95, "backdrop": 70, "balcony": 85},
}
_BLACKOUTS = {"lx-14/balcony", "lx-27/footlights", "lx-41/backdrop"}

_cue = dict(name="cue", needs="lightingCueID")
_zone = dict(name="zone", values=["footlights", "backdrop", "balcony"])

TOOL = dict(
    id="lighting",
    description="Inspect stage lighting cues and control individual lighting zones within a cue.",
    operations=[
        dict(id="lighting.resolve", goal="lighting cue identifier from cue name",
             inputs=[dict(name="cueName", values=list(_CUES))], produces="lightingCueID"),
        dict(id="lighting.fade", goal="fade time in seconds for a stage lighting cue", inputs=[_cue]),
        dict(id="lighting.level", goal="recorded brightness percentage for a zone in a lighting cue",
             inputs=[_cue, _zone]),
        dict(id="lighting.status", goal="whether a zone in a lighting cue is enabled or blacked out",
             inputs=[_cue, _zone]),
        dict(id="lighting.blackout", goal="black out a lighting zone for one cue",
             inputs=[_cue, _zone], check=dict(read="lighting.status", equals="blacked out")),
        dict(id="lighting.restore", goal="restore a blacked out lighting zone for one cue",
             inputs=[_cue, _zone], check=dict(read="lighting.status", equals="enabled")),
    ],
)


def invoke(op, args, state):
    if op == "lighting.resolve":
        return _CUES[args["cueName"]]
    cue = args["cue"]
    if op == "lighting.fade":
        return _FADES[cue]
    zone = args["zone"]
    level = _LEVELS[cue][zone]
    if op == "lighting.level":
        return f"{level}%"
    key = f"{cue}/{zone}"
    if op == "lighting.status":
        return state.get(key, "blacked out" if key in _BLACKOUTS else "enabled")
    if op in ("lighting.blackout", "lighting.restore"):
        state[key] = "blacked out" if op == "lighting.blackout" else "enabled"
        return "accepted"
    raise ValueError(op)


_winter = ("lighting.resolve", {"cueName": "Winter Sun"})
_lanterns = ("lighting.resolve", {"cueName": "Lanterns"})
_encore = ("lighting.resolve", {"cueName": "Encore"})

CASES = [
    ("lights-fade", "How long is the fade for the Winter Sun lighting cue?",
     [_winter, ("lighting.fade", {"cue": "lx-14"})], "6 s"),
    ("lights-timing", "I need the Lanterns cue's fade time in seconds.",
     [_lanterns, ("lighting.fade", {"cue": "lx-27"})], "2.5 s"),
    ("lights-level", "What brightness percentage is recorded for the footlights in Encore?",
     [_encore, ("lighting.level", {"cue": "lx-41", "zone": "footlights"})], "95%"),
    ("lights-dimmer", "For the winter sun cue, what's the backdrop dimmer set to?",
     [_winter, ("lighting.level", {"cue": "lx-14", "zone": "backdrop"})], "80%"),
    ("lights-balcony", "Could you check the balcony lighting level in the Lanterns cue?",
     [_lanterns, ("lighting.level", {"cue": "lx-27", "zone": "balcony"})], "15%"),
    ("lights-dark", "Are the footlights blacked out during Lanterns?",
     [_lanterns, ("lighting.status", {"cue": "lx-27", "zone": "footlights"})], "blacked out"),
    ("lights-enabled", "I'd like to know whether the Encore cue has the balcony lights enabled.",
     [_encore, ("lighting.status", {"cue": "lx-41", "zone": "balcony"})], "enabled"),
    ("lights-check", "Check for a blackout on the backdrop in the Encore lighting cue.",
     [_encore, ("lighting.status", {"cue": "lx-41", "zone": "backdrop"})], "blacked out"),

    ("lights-blackout", "Black out the backdrop for the Lanterns cue.",
     [_lanterns, ("lighting.blackout", {"cue": "lx-27", "zone": "backdrop"}),
      ("lighting.status", {"cue": "lx-27", "zone": "backdrop"})], "blacked out"),
    ("lights-darken", "For Winter Sun, please switch off the footlights.",
     [_winter, ("lighting.blackout", {"cue": "lx-14", "zone": "footlights"}),
      ("lighting.status", {"cue": "lx-14", "zone": "footlights"})], "blacked out"),
    ("lights-restore", "Restore the balcony lights in the Winter Sun cue.",
     [_winter, ("lighting.restore", {"cue": "lx-14", "zone": "balcony"}),
      ("lighting.status", {"cue": "lx-14", "zone": "balcony"})], "enabled"),
    ("lights-relight", "Could you bring the backdrop lights back on for Encore?",
     [_encore, ("lighting.restore", {"cue": "lx-41", "zone": "backdrop"}),
      ("lighting.status", {"cue": "lx-41", "zone": "backdrop"})], "enabled"),

    ("lights-advice", "How would I black out the footlights for Encore myself?", [], None),
    ("lights-prohibition", "Don't restore the balcony lights for Winter Sun. Leave them alone.", [], None),
    ("lights-incomplete", "Black out the balcony lights for one cue.", [], None),
    ("lights-unsupported", "Change the fade time of the Lanterns lighting cue to ten seconds.", [], None),
]

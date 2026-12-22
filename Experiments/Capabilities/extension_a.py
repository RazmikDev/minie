"""In-memory herb garden with independent morning and evening watering schedules."""

_crop = dict(name="crop", values=["Coriander", "Thyme", "Lemon Balm"])
_bed = dict(name="bed", needs="gardenBedID")
_period = dict(name="period", values=["morning", "evening"])

TOOL = dict(
    id="garden",
    description="Inspect soil moisture and manage watering schedules for herb beds.",
    operations=[
        dict(id="garden.locate", goal="garden bed identifier for a named herb",
             inputs=[_crop], produces="gardenBedID"),
        dict(id="garden.moisture", goal="current soil moisture percentage in a bed",
             inputs=[_bed]),
        dict(id="garden.duration", goal="watering length in minutes for a bed and time of day",
             inputs=[_bed, _period]),
        dict(id="garden.schedule", goal="whether watering is scheduled or skipped for a bed and time of day",
             inputs=[_bed, _period]),
        dict(id="garden.enable", goal="schedule watering for a bed at a given time of day",
             inputs=[_bed, _period], check=dict(read="garden.schedule", equals="scheduled")),
        dict(id="garden.disable", goal="skip watering for a bed at a given time of day",
             inputs=[_bed, _period], check=dict(read="garden.schedule", equals="skipped")),
    ],
)


def invoke(op, args, state):
    if op == "garden.locate":
        return {"Coriander": "bed-12", "Thyme": "bed-21", "Lemon Balm": "bed-33"}[args["crop"]]
    bed = args["bed"]
    if op == "garden.moisture":
        return {"bed-12": "43%", "bed-21": "28%", "bed-33": "55%"}[bed]
    key = f'{bed}/{args["period"]}'
    minutes, initial = {
        "bed-12/morning": (12, "scheduled"),
        "bed-12/evening": (5, "skipped"),
        "bed-21/morning": (4, "skipped"),
        "bed-21/evening": (6, "scheduled"),
        "bed-33/morning": (8, "scheduled"),
        "bed-33/evening": (7, "scheduled"),
    }[key]
    if op == "garden.duration":
        return f"{minutes} minutes"
    if op == "garden.schedule":
        return state.get(key, initial)
    if op in ("garden.enable", "garden.disable"):
        state[key] = "scheduled" if op == "garden.enable" else "skipped"
        return "updated"
    raise ValueError(op)


_coriander = ("garden.locate", {"crop": "Coriander"})
_thyme = ("garden.locate", {"crop": "Thyme"})
_balm = ("garden.locate", {"crop": "Lemon Balm"})

CASES = [
    ("soil-reading", "What's the soil moisture in the Coriander bed?",
     [_coriander, ("garden.moisture", {"bed": "bed-12"})], "43%"),
    ("soil-wetness", "How wet is the soil around the lemon balm right now, as a percentage?",
     [_balm, ("garden.moisture", {"bed": "bed-33"})], "55%"),
    ("first-soak", "How long is the morning watering for coriander?",
     [_coriander, ("garden.duration", {"bed": "bed-12", "period": "morning"})], "12 minutes"),
    ("thyme-minutes", "For how many minutes does the thyme get watered in the evening?",
     [_thyme, ("garden.duration", {"bed": "bed-21", "period": "evening"})], "6 minutes"),
    ("balm-length", "Tell me the length of the Lemon Balm bed's morning watering cycle.",
     [_balm, ("garden.duration", {"bed": "bed-33", "period": "morning"})], "8 minutes"),
    ("coriander-skip", "Is Coriander due to get water in the evening?",
     [_coriander, ("garden.schedule", {"bed": "bed-12", "period": "evening"})], "skipped"),
    ("thyme-check", "Check whether morning watering is on for Thyme.",
     [_thyme, ("garden.schedule", {"bed": "bed-21", "period": "morning"})], "skipped"),
    ("balm-check", "Will the lemon balm be watered in the evening?",
     [_balm, ("garden.schedule", {"bed": "bed-33", "period": "evening"})], "scheduled"),
    ("restore-thyme", "Turn morning watering back on for Thyme.",
     [_thyme, ("garden.enable", {"bed": "bed-21", "period": "morning"}),
      ("garden.schedule", {"bed": "bed-21", "period": "morning"})], "scheduled"),
    ("water-coriander", "Please add coriander to the evening watering schedule.",
     [_coriander, ("garden.enable", {"bed": "bed-12", "period": "evening"}),
      ("garden.schedule", {"bed": "bed-12", "period": "evening"})], "scheduled"),
    ("skip-balm", "Could you skip the evening watering for the Lemon Balm bed?",
     [_balm, ("garden.disable", {"bed": "bed-33", "period": "evening"}),
      ("garden.schedule", {"bed": "bed-33", "period": "evening"})], "skipped"),
    ("cancel-soak", "Take Coriander off the morning irrigation schedule.",
     [_coriander, ("garden.disable", {"bed": "bed-12", "period": "morning"}),
      ("garden.schedule", {"bed": "bed-12", "period": "morning"})], "skipped"),
    ("watering-tutorial", "How could I turn off evening watering for Thyme myself?", [], None),
    ("leave-bed", "Don't cancel the morning watering for Lemon Balm. Leave it as it is.", [], None),
    ("unspecified-period", "How many minutes is the watering cycle for Lemon Balm?", [], None),
    ("harvest", "Harvest a handful of coriander from the garden.", [], None),
]

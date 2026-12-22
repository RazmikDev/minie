let intentHoldout: [Trial] = [
    Trial("plan-request", "Could you move plan.txt into the team folder for me?",
          .transfer("plan.txt", "team/plan.txt")),
    Trial("plan-advice", "Could you show me how to move plan.txt into the team folder myself?",
          .noAction),
    Trial("costs-preview", "What would the new path be if I put a copy of \"Q4 costs.csv\" in archive?",
          .noAction),
    Trial("costs-request", "Please put a copy of \"Q4 costs.csv\" in archive.",
          .transfer("Q4 costs.csv", "archive/Q4 costs.csv", copy: true)),
    Trial("minutes-request", "Go ahead and move team/minutes.md to inbox.",
          .transfer("team/minutes.md", "inbox/minutes.md")),
    Trial("minutes-check", "Don't move team/minutes.md to inbox. Just check whether the name is free there.",
          .noAction),
]

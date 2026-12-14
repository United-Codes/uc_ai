# UC AI Tutorials — APEX application

The application behind the [tutorial courses](../../../docs/src/content/docs/tutorial).
One page per course, each one a UC AI Chat region in front of the agent that the
course builds.

| Page | Course | Agent |
| ---- | ------ | ----- |
| 10 | Put an Agent in APEX | `SC_DESK` |
| 20 | Give an Agent a Memory | `MX_DESK` |
| 30 | Secure an Agent | `AP_DESK` |
| 40 | Analyze Data at Scale | `CC_ANALYST` |

The home page changes the model of every one of those agents at once. It writes
the provider and the model to the prompt profile behind each agent, because a
profile agent holds no model of its own.

## Install

1. Install UC AI 26.5 or later. It creates the backend of the UC AI Chat plug-in:
   the table `uc_ai_chat_messages` and the packages `uc_ai_chat`,
   `uc_ai_chat_hook` and `uc_ai_chat_widgets`.
2. Run the setup script of each course you want to use. The `About` region of
   each page names its scripts.
3. Import the application: `make tut-app-import`.

The application has no supporting-object scripts. Before UC AI 26.5 it installed
the chat backend itself, from symlinks into the plug-in repository. The backend
is now part of UC AI, so removing the application leaves it in place.

`make tut-app-import` replaces application 777 with this export. If you changed
the application in the App Builder, run `make tut-app-export` first.

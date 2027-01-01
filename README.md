# Thirty First Night Voila — Court Game

A multiplayer courtroom game about **what happened on the first night**.

## Roles

- **Accused** — defend yourself
- **Accuser** — make your case
- **Lawyer** — represent the accused
- **Judge** — hear arguments and deliver the verdict (Guilty / Not guilty)

## How to play

1. Open the live site and enter your name.
2. The game assigns you a role for the current case.
3. At least 3 players are needed to start.
4. Take turns speaking in court. Judges can vote Guilty or Not guilty.
5. When the case ends, start the next one.

## Tech

Static frontend talking to a Supabase backend (RPC endpoints for join, messages, votes, case state).

## Deploy

Hosted on Vercel from this repo.
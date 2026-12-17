# 0298 (bug): tree の callback の中から detached の Task で close を待つと、close が自分の lease を待って戻らない

起票日: 2026-12-18

## 概要

本文は反証レビューの後に入れる (288 の G4 で見つけたもの)。

<!--
@license
Copyright (c) Audanika. All Rights Reserved.

Use of this source code is governed by terms that can be
found in the LICENSE file in the root of this package.
-->

# Die iOS-Session folgt dem offenen Eingang

## Motivation

- Unter iOS nahm die Session mit dem ersten geöffneten Eingang die Kategorie
  für Wiedergabe und Aufnahme an und behielt sie bis zu ihrem Ende. Eine App,
  die einmal aufgenommen hatte, spielte danach in diesem Modus weiter, mit
  anderem Pegel und anderer Route.
- Ein Stream begann seine Uhr immer bei 0. Ein Stream, der den Platz eines
  anderen einnimmt, konnte dessen Zeit nicht fortsetzen.

## Strategie

- Kategorie und Modus aus den offenen Streams ableiten, jedes Mal, wenn einer
  öffnet oder schließt, statt sich zu merken, dass es einmal einen Eingang gab.
- Dem Stream beim Öffnen die erste Sample-Position mitgeben.

## Die Session

- Solange ein Stream einen Eingang hat, ist die Kategorie Wiedergabe und
  Aufnahme, mit dem Messmodus, wenn ein Stream ihn verlangt. Schloss der letzte
  Eingang, ist sie wieder Wiedergabe.
- Die Entscheidung ist eine Funktion ohne iOS darin, ein nativer Test hält sie
  als Tabelle; nur der Aufruf, der die Kategorie setzt, braucht ein Gerät.
- Das Backend erfährt es, wenn ein Stream endgültig geschlossen wurde und wenn
  ein Öffnen scheiterte. Ein Stream, der sein Gerät bei einer Erholung neu
  öffnet, wechselt die Kategorie nicht hin und her.

## Die Uhr

- `AudIoStreamConfig.startPosition` ist die Sample-Position des ersten Blocks.
  Eine spätere Lücke zählt von dort.
- Die Konfiguration wuchs um ein Feld; die C-API ist Version 4. Aufrufer, die
  gegen Version 3 gebaut sind, geben das kürzere Struct und beginnen bei 0.

## Nachweis

- 71 native Tests auf dem Null-Gerät unter Address-, Undefined-Behaviour-,
  Realtime- und Thread-Sanitizer; 82 Tests in Dart.
- Das Beispiel baut für iOS ohne Signatur.

## Offene Punkte

- Was iOS aus der Kategorie macht, zeigt nur ein Gerät: Ein Ton muss hinter dem
  letzten Eingang so laut sein wie vor dem ersten.

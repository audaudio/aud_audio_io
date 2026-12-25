<!--
@license
Copyright (c) Audanika. All Rights Reserved.

Use of this source code is governed by terms that can be
found in the LICENSE file in the root of this package.
-->

# Geräte wählen und Busse auf ihre Kanäle legen

## Motivation

- Ein Stream öffnete sein Gerät einmal und blieb darauf, und er kannte einen Bus
  je Richtung. Wer ein Interface mit acht Kanälen hat, konnte auf zweien spielen.
- Schlimmer: Ein dritter Kanal war in den ersten beiden zu hören. miniaudio
  mischt die Kanäle, wenn ihre Zahl von der des Geräts abweicht.

## Strategie

- Zuerst jeden Kanal an seine Nummer; ohne das bedeutet eine Map nichts.
- Der laufende Stream wechselt seine Geräte, so bleiben Uhr und Client erhalten.
- Der Audio-Thread führt die Map aus, die Tabellen entstehen anderswo.
- Sagen, was geschah - ausgewichen, Kanäle fehlen -, statt es zu verbergen.

## Breite Geräte

- Auf macOS und Windows wird ein Gerät mit mehr als zwei Kanälen ganz geöffnet,
  bis 32, und der Stream zählt die Kanäle selbst. miniaudio wandelt dann keine.
- miniaudio kannte nur den ersten Stream eines macOS-Geräts: Von zwei Interfaces
  in einem Aggregate-Gerät öffnete es eines. Die eingebundene Kopie nimmt nun
  alle Streams.
- iOS und Android werden um die Kanäle gebeten, die eine Map braucht, ohne Map um
  höchstens zwei: Mehr zu verlangen kann den Weg mit niedriger Latenz kosten.
- Das Format nennt die Kanäle des Geräts neben denen des Streams.

## Die Geräte eines laufenden Streams

```mermaid
sequenceDiagram
  Client->>Stream: setDevices(output, input)
  Stream->>Worker: neu öffnen
  Worker->>Gerät: altes schließen, neues öffnen
  alt es öffnet
    Worker-->>Client: recovered oder formatChanged
  else es ist fort
    Worker->>Gerät: Standardgerät öffnen
    Worker-->>Client: recovered, outputFellBack
  end
```

- Nur die Richtung, deren Gerät verschwand, weicht aus. Von selbst kehrt der
  Stream nicht zurück; ein Wackelkontakt ließe ihn sonst hin und her springen.
- Unter iOS wählt das System den Ausgang. `choosesOutput` sagt es vorher.

## Die Map

- `AudChannelMap` ist eine Liste von Routen: ein Kanal eines Busses zu einem
  Kanal des Geräts. `consecutive`, `stacked` und `withBus` bauen die üblichen.
- Eine neue Map erreicht den Audio-Thread über eine lock-freie Queue und
  übernimmt mit einer Blende von 5 ms; die alten Tabellen kommen zurück und
  werden anderswo freigegeben.
- Eine Route zu einem Kanal, den das Gerät nicht hat, ist still und bleibt
  erhalten: Sie klingt, sobald ein Gerät den Kanal hat.

## Nachweis

- 104 native Tests unter ASan/UBSan, ThreadSanitizer und RealtimeSanitizer, auf
  einem Null-Gerät mit einem Interface von acht Kanälen, das kommt und geht.
- Auf einem MacBook Pro wechselte der Integrationstest in etwa 70 ms zwischen den
  Lautsprechern und einem Aggregate-Gerät und wich in etwa 150 ms aus, als dieses
  verschwand, ohne Aussetzer.

## Offene Punkte

- Noch auf keiner Plattform hat jemand ein Interface mit mehr als zwei Kanälen
  gehört.
- iOS, Android und Windows: Wechsel und Map sind auf Geräten ungetestet; der
  Windows-Code wurde auf dem Mac, auf dem er entstand, nicht kompiliert.
- Ein Aggregate-Gerät aus zwei Interfaces: Die Änderung in miniaudio lief mit
  einer behaupteten Kanalzahl auf den Lautsprechern, nicht auf so einem Gerät.
- Zwei Geräte mit je eigener Uhr brauchen ein Aggregate-Gerät des Systems.

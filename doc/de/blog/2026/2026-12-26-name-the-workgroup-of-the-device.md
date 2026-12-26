<!--
@license
Copyright (c) Audanika. All Rights Reserved.

Use of this source code is governed by terms that can be
found in the LICENSE file in the root of this package.
-->

# Die Workgroup des Geräts nennen

## Motivation

- Ein Renderer kann einen Block auf eigene Threads verteilen. Das System lässt sie
  nur dann nach der Frist des Geräts laufen, wenn sie der Workgroup seines
  Audio-Threads beitreten.
- Auf dem Mac kann jeder die Workgroup eines Geräts lesen. Auf iPhone und iPad kennt
  sie nur die Ausgabe-Unit, und die steckt in diesem Paket.

## Strategie

- Die Workgroup je Stream herausgeben, auf iOS wie auf macOS.
- Keine geben, wo es keine gibt: auf anderen Plattformen, beim Null-Gerät, bei einem
  Stream ohne Gerät.

## Umsetzung

- `aud_io_stream_workgroup` liest sie auf macOS vom Gerät und auf iOS von der
  Ausgabe-Unit, bei einem Stream ohne Ausgabe von der Eingabe-Unit. Der Aufrufer
  gibt sie mit `aud_io_workgroup_release` zurück.
- `AudIoStreamFfi.withWorkgroup` macht beides um eine Funktion herum; in Dart bleibt
  nichts freizugeben.
- Ein neues Gerät hat eine andere Workgroup, auch wenn das Format bleibt und der
  Stream nur `recovered` meldet. Eine App liest sie nach jedem `started` neu, das
  in beiden Fällen folgt, und nach `routeChanged`.
- Die Version der API ist 6.

## Ergebnis

- Das Null-Gerät hat keine; die Geräte eines Macs und des iOS-Simulators nennen
  eine, belegt durch den Integrationstest.

## Offene Punkte

- Was es auf einem Gerät bringt, wurde vorher mit einer Kopie dieses Pakets
  gemessen: Ein Block mit vier Threads brauchte auf einem iPad 65 statt 97 µs.

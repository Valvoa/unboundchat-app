# No Play delivery is configured in this app. Fail if these optional Flutter
# roots become reachable instead of silently retaining their Play SDK links.
-checkdiscard class io.flutter.embedding.android.FlutterPlayStoreSplitApplication
-checkdiscard class io.flutter.embedding.engine.deferredcomponents.PlayStoreDeferredComponentManager**

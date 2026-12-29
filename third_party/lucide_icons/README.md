# lucide_icons

Lucide Icons ([lucide.dev](https://lucide.dev)) for Flutter. Visit the website for the full list of icons

## Example
```dart
Icon(LucideIcons.activity);
```

## Vendored provenance

UnboundChat vendors the pub.dev `lucide_icons` 0.257.0 archive, SHA-256
`ad24d0fd65707e48add30bebada7d90bff2a1bba0a72d6e9b19d44246b0e83c4`.
The minimal runtime patch replaces the now-illegal `IconData` subclass with a
typedef and emits plain `IconData` constants while retaining upstream
codepoints, the `Lucide` font family, and the `lucide_icons` font package. The
focused local gate replaces the unused legacy lint dependency; generation
dependencies remain unchanged.

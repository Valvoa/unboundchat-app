/// PDF exception class.
class PdfException implements Exception {
  /// Creates a new [PdfException].
  const PdfException(this.message, [this.errorCode]);

  /// Exception message.
  final String message;

  /// Optional error code.
  final int? errorCode;
  @override
  String toString() => 'PdfException: $message';
}

/// PDF exception for password related errors.
class PdfPasswordException extends PdfException {
  /// Creates a new [PdfPasswordException].
  const PdfPasswordException(super.message);
}

/// UnboundChat patch (pdfrx_engine): the document declares more pages than
/// `Pdfrx.maxPageCount` allows. It was closed before any page was measured.
class PdfTooManyPagesException extends PdfException {
  /// Creates a new [PdfTooManyPagesException].
  const PdfTooManyPagesException({required this.pageCount, required this.maxPageCount})
    : super('The document declares more pages than allowed.');

  /// The page count the document declares.
  final int pageCount;

  /// The limit it exceeded.
  final int maxPageCount;
}

import 'package:flutter_test/flutter_test.dart';
import 'package:paper_reader/import/import_record.dart';
import 'package:paper_reader/import/pdf_download.dart';
import 'package:paper_reader/import/pdf_source.dart';

void main() {
  group('Unpaywall 全文地址', () {
    test('优先 best_oa_location 的 url_for_pdf', () {
      final url = pdfUrlFromUnpaywall({
        'best_oa_location': {
          'url': 'https://example.org/article',
          'url_for_pdf': 'https://example.org/article.pdf',
        },
        'oa_locations': [
          {'url_for_pdf': 'https://other.org/paper.pdf'},
        ],
      });
      expect(url, 'https://example.org/article.pdf');
    });

    test('没有 best 时退回 oa_locations 里第一个 PDF', () {
      final url = pdfUrlFromUnpaywall({
        'best_oa_location': null,
        'oa_locations': [
          {'url': 'https://a.org/landing'},
          {'url_for_pdf': 'https://b.org/full.pdf'},
        ],
      });
      expect(url, 'https://b.org/full.pdf');
    });

    test('只有落地页时返回空：拿 HTML 当 PDF 存进去打不开', () {
      final url = pdfUrlFromUnpaywall({
        'best_oa_location': {'url': 'https://a.org/landing'},
        'oa_locations': [
          {'url': 'https://a.org/landing'},
        ],
      });
      expect(url, isNull);
    });

    test('非 http(s) 链接不接受', () {
      expect(
        pdfUrlFromUnpaywall({
          'best_oa_location': {'url_for_pdf': 'ftp://a.org/x.pdf'},
        }),
        isNull,
      );
    });
  });

  group('CrossRef 链接', () {
    test('只挑声明为 application/pdf 或形如 .pdf 的链接', () {
      final url = pdfUrlFromCrossref({
        'link': [
          {'content-type': 'text/html', 'URL': 'https://doi.org/10.1/x'},
          {'content-type': 'application/pdf', 'URL': 'https://p.org/x.pdf'},
        ],
      });
      expect(url, 'https://p.org/x.pdf');
    });

    test('没有 PDF 声明时返回空', () {
      expect(
        pdfUrlFromCrossref({
          'link': [
            {'content-type': 'text/html', 'URL': 'https://doi.org/10.1/x'},
          ],
        }),
        isNull,
      );
    });
  });

  test('PDF 魔数校验：HTML 落地页会被拒绝', () {
    expect(looksLikePdf('%PDF-1.7'.codeUnits), isTrue);
    expect(looksLikePdf('<!DOCTYPE html>'.codeUnits), isFalse);
    expect(looksLikePdf([0x25, 0x50]), isFalse);
  });

  test('copyWith 只覆盖指定字段，附件与失败原因互不干扰', () {
    const record = ImportRecord(
      sourceType: 'arxiv',
      sourceKey: '2401.00001',
      title: 'A Paper',
      pdfUrl: 'https://arxiv.org/pdf/2401.00001',
    );
    const seed = AttachmentSeed(
      relPath: 'pdf/aa/x.pdf',
      sha256: 'x',
      byteSize: 10,
      originalName: 'x.pdf',
    );

    final attached = record.copyWith(attachment: seed);
    expect(attached.attachment?.sha256, 'x');
    expect(attached.pdfUrl, record.pdfUrl);
    expect(attached.title, 'A Paper');

    final failed = record.copyWith(pdfError: '403');
    expect(failed.attachment, isNull);
    expect(failed.pdfError, '403');
    expect(failed.pdfUrl, record.pdfUrl);
  });
}

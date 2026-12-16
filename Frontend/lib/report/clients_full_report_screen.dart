import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:file_picker/file_picker.dart';
import '../../core/auth/auth_session.dart';
import '../../shared/utils/dashboard_image_normalizer.dart';
import '../../shared/utils/dashboard_image_validation.dart';
import '../../services/api_config.dart';
// ✅ Correct package import
import 'package:godigital_portal/report/data/full_report_service.dart';
import 'package:godigital_portal/report/report_providers.dart';
import 'package:godigital_portal/report/report_brand.dart';

class ClientsFullReportScreen extends StatefulWidget {
  const ClientsFullReportScreen({super.key, required this.business});
  final Map<String, dynamic> business;
  @override
  State<ClientsFullReportScreen> createState() =>
      _ClientsFullReportScreenState();
}

String _templateFieldKey(dynamic value) =>
    value?.toString().trim().toLowerCase() ?? '';

class _ReportQualityItem {
  const _ReportQualityItem({required this.message, required this.severity});

  final String message;
  final _ReportQualitySeverity severity;
}

enum _ReportQualitySeverity { blocking, warning, ready }

class _ClientsFullReportScreenState extends State<ClientsFullReportScreen> {
  int? _editingSubmissionId;
  bool _loadingReport = true;
  bool _reportLocked = false;
  Timer? _approvalTimer;

  void _lockApprovedReport() {
    if (!mounted) return;
    _draftSaveTimer?.cancel();
    _approvalTimer?.cancel();
    setState(() => _reportLocked = true);
  }

  void _checkApprovalError(Object error) {
    if (RegExp(
      'approved|read-only|no longer be edited',
      caseSensitive: false,
    ).hasMatch('$error')) {
      _lockApprovedReport();
    }
  }

  Future<void> _checkApproval() async {
    final id = _editingSubmissionId;
    if (id == null || _reportLocked || !mounted) return;
    final period = _reportingMonth.split('-');
    try {
      final status = await reportService.submissionStatus(
        company: widget.business['name']?.toString() ?? '',
        month: int.parse(period[1]),
        year: int.parse(period[0]),
        submissionId: id,
      );
      if (status?['status'] == 'approved') _lockApprovedReport();
    } catch (_) {
      /* Writes independently enforce the approval lock. */
    }
  }

  String get _reportingMonth {
    final now = DateTime.now();
    final month =
        int.tryParse(widget.business['reportMonth']?.toString() ?? '') ??
        now.month;
    final year =
        int.tryParse(widget.business['reportYear']?.toString() ?? '') ??
        now.year;
    return '$year-${month.toString().padLeft(2, '0')}';
  }

  String get _defaultReportMonthLabel {
    final now = DateTime.now();
    final month =
        int.tryParse(widget.business['reportMonth']?.toString() ?? '') ??
        now.month;
    final year =
        int.tryParse(widget.business['reportYear']?.toString() ?? '') ??
        now.year;
    const months = <String>[
      'January',
      'February',
      'March',
      'April',
      'May',
      'June',
      'July',
      'August',
      'September',
      'October',
      'November',
      'December',
    ];
    return month >= 1 && month <= 12 ? '${months[month - 1]} $year' : '$year';
  }

  String get _uploadStepSubtitle => widget.business['resumeDraftId'] != null
      ? 'Saved dashboard screenshots are restored. Add more or continue to review the report.'
      : 'Add screenshots, then continue to review the report.';

  Future<void> _loadTemplateFields() async {
    final templateFuture = _activeTemplateFuture;
    try {
      if (widget.business['editHistoryId'] != null) {
        _lockApprovedReport();
        return;
      }
      final template = await templateFuture;
      final templateId = (template?['id'] as num?)?.toInt();
      if (templateId == null || templateId < 1) {
        if (!mounted || templateFuture != _activeTemplateFuture) return;
        setState(() {
          _templateFields = const [];
          _templateFieldValues.clear();
          _reportDraftId = null;
          _templateFieldsError = 'There is no active report template.';
        });
        return;
      }

      final fieldsFuture = reportService.reportTemplateFields(templateId);
      final rawClientId =
          widget.business['id'] ?? widget.business['businessId'];
      final clientId = int.tryParse(rawClientId?.toString() ?? '');
      final clientName = widget.business['name']?.toString().trim() ?? '';
      int? draftId;
      var draftFields = <Map<String, dynamic>>[];
      Map<String, dynamic>? reportDraftData;
      var restoredSeparateDraftImages = false;
      if (_editingSubmissionId != null) {
        reportDraftData = await reportService.rejectedSubmissionData(
          _editingSubmissionId!,
        );
        draftId = int.tryParse(reportDraftData['draftId']?.toString() ?? '');
        // Legacy pending submissions may have been created before shared
        // workflow drafts existed. Attach one when the report is reopened so
        // it becomes visible in Draft Folder and both assigned handlers work
        // on the same client/month workspace from this point onward.
        if (draftId == null && clientName.isNotEmpty) {
          draftId = await reportService.openReportDraft(
            clientId: clientId != null && clientId > 0 ? clientId : null,
            clientName: clientName,
            templateId: templateId,
            reportingMonth: _reportingMonth,
            reportName: '$clientName report',
          );
          reportDraftData['draftId'] = draftId;
        }
        if (draftId != null)
          draftFields = await reportService.reportDraftFields(draftId);
      } else if (clientName.isNotEmpty) {
        final resumeDraftId = int.tryParse(
          widget.business['resumeDraftId']?.toString() ?? '',
        );
        final fresh = widget.business['startFreshReport'] == true;
        draftId =
            resumeDraftId ??
            _reportDraftId ??
            await reportService.openReportDraft(
              clientId: clientId != null && clientId > 0 ? clientId : null,
              clientName: clientName,
              templateId: templateId,
              reportingMonth: _reportingMonth,
              reportName: '$clientName report',
              startFresh: fresh,
            );
        // The backend deliberately returns one shared draft for a client and
        // month. This must be restored even when the entry point was the
        // "New report" button; otherwise a second handler sees an empty
        // workspace and can overwrite dashboards already saved by a colleague.
        final reportDataFuture = reportService.reportDraftData(draftId);
        final draftLoad = await Future.wait<dynamic>([
          reportService.reportDraftFields(draftId),
          reportDataFuture,
        ]);
        draftFields = List<Map<String, dynamic>>.from(draftLoad[0] as List);
        reportDraftData = draftLoad[1] as Map<String, dynamic>?;
        final historyId = int.tryParse(
          widget.business['editHistoryId']?.toString() ?? '',
        );
        if (historyId != null && historyId > 0) {
          final historical = await reportService.clientHistoryReportData(
            historyId,
          );
          // Older history records omitted screenshot bytes. The draft for the
          // same client and month may still retain them.
          final savedImages = historical['allScreenshots'] is List
              ? historical['allScreenshots']
              : historical['screenshots'];
          if (savedImages is! List ||
              !savedImages.any(
                (image) =>
                    image is Map &&
                    image['bytesBase64']?.toString().isNotEmpty == true,
              )) {
            historical['allScreenshots'] =
                reportDraftData?['allScreenshots'] ??
                reportDraftData?['screenshots'] ??
                const [];
          }
          reportDraftData = historical;
        }
        // Keep two recovery copies for every shared draft. Newer saves carry
        // images in report_data, while older report workspaces stored them in
        // the screenshot table. This is required for both Resume Draft and
        // New Report because both can resolve to the same shared draft ID.
        try {
          final storedImages = await reportService.reportDraftScreenshots(
            draftId,
          );
          if (storedImages.isNotEmpty) {
            final restoredData = reportDraftData ?? <String, dynamic>{};
            final embedded = restoredData['allScreenshots'] is List
                ? restoredData['allScreenshots'] as List
                : restoredData['screenshots'] is List
                ? restoredData['screenshots'] as List
                : const <dynamic>[];
            final merged = _mergeRestoredScreenshots(embedded, storedImages);
            if (merged.length != embedded.length) {
              restoredData['allScreenshots'] = merged;
              reportDraftData = restoredData;
              // Persist the recovered copy into the modern draft format on
              // the next autosave, without asking the employee to upload it.
              restoredSeparateDraftImages = true;
            }
          }
        } catch (_) {
          // Older drafts may have no separately stored screenshot files.
        }
      }

      final fields = await fieldsFuture;
      final values = <String, String>{};
      for (final record in draftFields) {
        final key = _templateFieldKey(
          record['override_label'] ?? record['source_label'],
        );
        if (key.isEmpty) continue;
        values[key] =
            (record['override_value'] ?? record['extracted_value'] ?? '')
                .toString();
      }
      for (final field in fields.where(
        (field) => field['field_type'] == 'text',
      )) {
        final key = _templateFieldKey(field['field_key']);
        if (key.isNotEmpty) values.putIfAbsent(key, () => '');
      }
      final savedTemplateFields = reportDraftData?['templateFields'];
      if (savedTemplateFields is Map) {
        for (final entry in savedTemplateFields.entries) {
          final key = _templateFieldKey(entry.key);
          if (key.isNotEmpty) values[key] = entry.value?.toString() ?? '';
        }
      }

      if (!mounted || templateFuture != _activeTemplateFuture) return;
      if (_reportDraftId != draftId) {
        _powerPointEdits.clear();
        _powerPointLayout.clear();
        _powerPointLayoutUndo.clear();
        _powerPointLayoutRedo.clear();
        _powerPointLayoutDragActive = false;
        _powerPointCanvasZoom = 1.0;
        _slideComments.clear();
        _powerPointProviderSelection = null;
        _deletedPowerPointSlideIds.clear();
        _deletedPowerPointSlideTitles.clear();
        _selectedPowerPointSlideIndex = 0;
      }
      if (reportDraftData != null) {
        _draftDataVersion =
            int.tryParse(
              reportDraftData['_draftDataVersion']?.toString() ?? '',
            ) ??
            1;
        _draftSaveBaseData = _draftMetadata(reportDraftData);
        final embeddedImages = reportDraftData['allScreenshots'] is List
            ? reportDraftData['allScreenshots'] as List
            : reportDraftData['screenshots'] is List
            ? reportDraftData['screenshots'] as List
            : const <dynamic>[];
        // Images restored from the dedicated asset store are already durable.
        // Do not resend them as a large base64 autosave just because this
        // screen reopened; only legacy inline images need that migration.
        final hasStoredDraftImages =
            reportDraftData['_storedDraftImages'] == true;
        _draftImagesDirty = !hasStoredDraftImages &&
            (restoredSeparateDraftImages ||
                embeddedImages.any(
                  (image) =>
                      image is Map &&
                      image['bytesBase64']?.toString().isNotEmpty == true,
                ));
        _restoreReportDraftData(reportDraftData);
      } else {
        _draftDataVersion = 1;
        _draftSaveBaseData = null;
        _draftImagesDirty = true;
      }
      setState(() {
        _templateFields = fields;
        _templateFieldValues
          ..clear()
          ..addAll(values);
        _reportDraftId = draftId;
        _templateFieldsError = null;
        if (reportDraftData != null) {
          final savedWorkflow = reportDraftData['workflowState'];
          final workflow = savedWorkflow is Map
              ? Map<String, dynamic>.from(savedWorkflow)
              : const <String, dynamic>{};
          // Resuming a draft always opens Dashboard uploads first so saved
          // images can be reviewed, replaced, or supplemented before preview.
          final resumingDraft = widget.business['resumeDraftId'] != null;
          review = !resumingDraft && widget.business['editHistoryId'] != null;
          _templateView = workflow['view'] != 'form';
          if (widget.business['editHistoryId'] != null) _templateView = true;
          final hasUnassignedScreenshots = _hasUnassignedScreenshots;
          _providersDetected =
              !hasUnassignedScreenshots &&
              (workflow['providersDetected'] == true ||
                  workflow['providersDetected'] == 'true' ||
                  _hasAssignedDashboardUploads);
          _uploadsRead =
              !hasUnassignedScreenshots &&
              (workflow['uploadsRead'] == true ||
                  workflow['uploadsRead'] == 'true');
          _continueFromHistory = true;
          final restoredImages =
              uploads.values.fold<int>(
                0,
                (total, images) => total + images.length,
              ) +
              creativeShowcaseUploads.length +
              _templateScreenshotValues.length;
          final restoredValues = metrics.values.fold<int>(
            0,
            (total, values) =>
                total +
                values.values.where((value) => value.trim().isNotEmpty).length,
          );
          _restoredDraftSummary =
              'Restored $restoredImages image${restoredImages == 1 ? '' : 's'} and '
              '$restoredValues value${restoredValues == 1 ? '' : 's'} from this draft.';
        } else {
          _restoredDraftSummary =
              'New draft ready. Your work saves automatically.';
        }
      });
      if (review) _refreshTemplatePreview();
    } catch (error) {
      if (!mounted || templateFuture != _activeTemplateFuture) return;
      _checkApprovalError(error);
      setState(() => _templateFieldsError = '$error');
    } finally {
      if (mounted) setState(() => _loadingReport = false);
    }
  }

  void _restoreReportDraftData(Map<String, dynamic> reportData) {
    final savedManualFields = reportData['manualFields'];
    if (savedManualFields is Map) {
      for (final entry in savedManualFields.entries) {
        final section = entry.key.toString();
        final fields = entry.value;
        if (fields is List) {
          manualFields.putIfAbsent(section, () => <String>{})
            ..addAll(fields.map((field) => field.toString()));
        }
      }
    }
    final snapshots = reportData['snapshots'];
    if (snapshots is List) {
      for (final rawSnapshot in snapshots.whereType<Map>()) {
        final snapshot = Map<String, dynamic>.from(rawSnapshot);
        final sharedSection = const {
          'CHANNEL_SUMMARY': 'Channel Summary',
          'CREATIVES_PUBLISHED': 'Creatives Published',
          'NEXT_MONTH_PLAN': 'Next Month Plan',
        }[snapshot['provider']?.toString().toUpperCase()];
        final section =
            sharedSection ??
            _providerForDetection(snapshot['provider']) ??
            (snapshot['provider']?.toString().toUpperCase() == 'LOCAL_SEO'
                ? 'Google Business Profile Ranking by GMB Dashboard'
                : null);
        if (section == null) continue;
        final rawMetrics = snapshot['metrics'];
        if (rawMetrics is! Map) continue;
        final overrideValues = rawMetrics['export_overrides'];
        final source = overrideValues is Map ? overrideValues : rawMetrics;
        metrics[section] = {
          ...?metrics[section],
          for (final entry in source.entries)
            if (entry.key.toString() != 'export_overrides')
              entry.key.toString(): entry.value?.toString() ?? '',
        };
      }
    }

    final savedEdits = reportData['powerPointEdits'];
    if (savedEdits is Map) {
      _powerPointEdits.addAll(Map<String, String>.from(savedEdits));
    }
    final savedLayout = reportData['powerPointLayout'];
    if (savedLayout is Map) {
      _powerPointLayout
        ..clear()
        ..addAll({
          for (final entry in savedLayout.entries)
            if (entry.value is Map)
              entry.key.toString(): {
                for (final offset in (entry.value as Map).entries)
                  if (offset.value is num)
                    offset.key.toString(): (offset.value as num).toDouble(),
              },
        });
    }
    final savedComments = reportData['slideComments'];
    if (savedComments is Map) {
      _slideComments
        ..clear()
        ..addAll({
          for (final entry in savedComments.entries)
            if (entry.value?.toString().trim().isNotEmpty == true)
              entry.key.toString(): entry.value.toString().trim(),
        });
    }
    final deletedSlideIds = reportData['deletedSlideIds'];
    if (deletedSlideIds is List) {
      _deletedPowerPointSlideIds
        ..clear()
        ..addAll(deletedSlideIds.map((id) => id.toString()));
    }
    final deletedSlideTitles = reportData['deletedSlideTitles'];
    if (deletedSlideTitles is Map) {
      _deletedPowerPointSlideTitles
        ..clear()
        ..addAll({
          for (final entry in deletedSlideTitles.entries)
            entry.key.toString(): entry.value.toString(),
        });
    }
    final savedSelection = reportData['powerPointProviderSelection'];
    if (savedSelection is List) {
      _powerPointProviderSelection = savedSelection.whereType<String>().toSet();
    }
    final rawCoverEdits = reportData['cover_edits'];
    if (rawCoverEdits is Map) {
      coverEdits
        ..clear()
        ..addAll({
          for (final entry in rawCoverEdits.entries)
            entry.key.toString(): entry.value?.toString() ?? '',
        });
    }

    // Keep every uploaded source in the draft. `screenshots` can be a
    // deliberately filtered list used only by the current PPT export, while
    // `allScreenshots` is the complete employee workspace collection.
    // Fall back to the former field so reports saved before this change still
    // open normally.
    final rawScreenshots = reportData['allScreenshots'] is List
        ? reportData['allScreenshots']
        : reportData['screenshots'];
    if (rawScreenshots is List) {
      for (final rawScreenshot in rawScreenshots.whereType<Map>()) {
        final screenshot = Map<String, dynamic>.from(rawScreenshot);
        final base64 = screenshot['bytesBase64']?.toString();
        if (base64 == null || base64.isEmpty) continue;
        final image = XFile.fromData(
          base64Decode(base64),
          name:
              screenshot['originalFilename']?.toString() ??
              'saved_report_image',
          mimeType: screenshot['mimeType']?.toString() ?? 'image/jpeg',
        );
        final provider = screenshot['provider']?.toString() ?? '';
        if (provider.toUpperCase() == 'NEEDS_PROVIDER' ||
            provider.toLowerCase() == _needsProvider.toLowerCase()) {
          uploads.putIfAbsent(_needsProvider, () => <XFile>[]).add(image);
          continue;
        }
        if (provider.toUpperCase() == 'CREATIVE_SHOWCASE') {
          final slot = screenshot['slot']?.toString();
          if (slot != null && creativeShowcaseSlots.contains(slot)) {
            creativeShowcaseUploads[slot] = image;
            final inferredProvider =
                screenshot['creativeProvider']?.toString().trim() ??
                _providerLabelFromImageName(image.name);
            if (inferredProvider.isNotEmpty) {
              creativeShowcaseProviders[slot] = inferredProvider;
            }
          }
          continue;
        }
        final section = _providerForDetection(provider);
        if (section != null) {
          uploads.putIfAbsent(section, () => <XFile>[]).add(image);
        } else {
          _templateScreenshotValues['screenshot:${provider.toLowerCase()}'] =
              image;
        }
      }
    }
  }

  List<Map<String, dynamic>> _mergeRestoredScreenshots(
    List<dynamic> embedded,
    List<Map<String, dynamic>> stored,
  ) {
    final merged = <Map<String, dynamic>>[];
    final seen = <String>{};
    void add(dynamic raw) {
      if (raw is! Map) return;
      final image = Map<String, dynamic>.from(raw);
      final bytes = image['bytesBase64']?.toString() ?? '';
      if (bytes.isEmpty) return;
      final key = [
        image['provider']?.toString() ?? '',
        image['slot']?.toString() ?? '',
        image['originalFilename']?.toString() ?? '',
        bytes,
      ].join('|');
      if (seen.add(key)) merged.add(image);
    }

    for (final image in embedded) {
      add(image);
    }
    for (final image in stored) {
      add(image);
    }
    return merged;
  }

  Future<void> _pickTemplateScreenshot(String fieldKey) async {
    final selected = await picker.pickImage(source: ImageSource.gallery);
    if (selected == null || !mounted) return;
    final image = await _prepareReportImage(selected);
    if (image == null || !mounted) return;
    setState(() => _templateScreenshotValues[fieldKey] = image);
    _markDraftImagesChanged();
    _scheduleDraftSave();
  }

  bool get _canManageReports =>
      AuthSession.isAdmin || widget.business['canManageReports'] == true;

  bool _continueFromHistory = false;
  List<dynamic> _historyReports = <dynamic>[];
  static const providers = <String>[
    'Google Business Profile Dashboard',
    'Google Business Profile Ranking by GMB Dashboard',
    'Google Ads Dashboard',
    'Google Analytics Dashboard',
    'Google Search Console Dashboard',
    'YouTube Dashboard',
    'Facebook Dashboard',
    'Meta Ads Dashboard',
    'Instagram Dashboard',
    'LinkedIn Dashboard',
    'LinkedIn Ads Dashboard',
    'Twitter Dashboard',
    'Creatives Published',
    'Creative Showcase',
    'Next Month Plan',
  ];
  static const _needsProvider = 'Needs provider';
  static const creativeShowcaseSlots = <String>[
    'Poster 1',
    'Poster 2',
    'Poster 3',
    'Poster 4',
    'Poster 5',
    'Poster 6',
    'Poster 7',
    'Poster 8',
  ];
  static const labels = <String, String>{
    'search_impressions': 'Search impressions',
    'maps_impressions': 'Maps impressions',
    'calls': 'Calls',
    'website_clicks': 'Website clicks',
    'est_conversion_leads': 'Est. conversion leads',
    'bookings': 'Bookings',
    'posts_published': 'Posts published',
    'photos_added': 'Photos added',
    'new_reviews': 'New reviews',
    'review_replies': 'Review replies',
    'profile_name': 'Profile name',
    'location': 'Location',
    'top_search_keyword': 'Top search keyword',
    'searches': 'Searches',
    'optimization_done': 'Optimization done',
    'impressions': 'Impressions',
    'clicks': 'Clicks',
    'cost': 'Cost',
    'spend': 'Spend',
    'conversions': 'Conversions',
    'ctr': 'CTR',
    'cpc': 'CPC',
    'watch_time': 'Watch time',
    'subscribers': 'Subscribers',
    'likes': 'Likes',
    'comments': 'Comments',
    'reach': 'Reach',
    'engagements': 'Engagements',
    'followers': 'Followers',
    'link_clicks': 'Link clicks',
    'leads': 'Leads',
    'profile_visits': 'Profile visits',
    'active_users': 'Active users',
    'new_users': 'New users',
    'sessions': 'Sessions',
    'engaged_sessions': 'Engaged sessions',
    'engagement_rate': 'Engagement rate',
    'event_count': 'Event count',
    'total_revenue': 'Total revenue',
    'average_ctr': 'Average CTR',
    'average_position': 'Average position',
  };
  // A dashboard image unlocks its exact report-template pages. Values never
  // sit under the image page unless that page itself is a dashboard table.
  static const previewPagesForDashboard = <String, List<String>>{
    'Google Business Profile Dashboard': [
      'Google Business Profile',
      'Google Business Profile Dashboard',
    ],
    'Google Business Profile Ranking by GMB Dashboard': [
      'Google Business Profile Ranking by GMB Dashboard',
    ],
    'Google Ads Dashboard': ['Google Ads', 'Google Ads Dashboard'],
    'Google Analytics Dashboard': ['Google Analytics Dashboard'],
    'Google Search Console Dashboard': ['Google Search Console Dashboard'],
    'YouTube Dashboard': ['YouTube', 'YouTube Dashboard'],
    'Facebook Dashboard': ['Facebook', 'Facebook Dashboard'],
    'Meta Ads Dashboard': ['Meta Ads', 'Meta Ads Dashboard'],
    'Instagram Dashboard': ['Instagram', 'Instagram Dashboard'],
    'LinkedIn Dashboard': ['LinkedIn', 'LinkedIn Dashboard'],
    'LinkedIn Ads Dashboard': ['LinkedIn Ads', 'LinkedIn Ads Dashboard'],
    'Twitter Dashboard': ['Twitter / X', 'Twitter / X Dashboard'],
    'Creatives Published': ['Creatives Published'],
    'Creative Showcase': ['Creative Showcase'],
    'Next Month Plan': ['Next Month Plan'],
  };
  // These pages are the core report input areas. They must remain available
  // for manual entry even when a client did not supply a dashboard image.
  // Export filtering still omits every provider that has no entered value.
  static const mandatoryPreviewPages = <String>[
    'Channel Summary',
    'Creatives Published',
    'Creative Showcase',
    'Next Month Plan',
  ];
  static const previewPageFields = <String, List<String>>{
    'Client Monthly Report (Cover Page)': [
      'client_brand',
      'report_month',
      'date_range',
      'prepared_by',
    ],
    'Channel Summary': [
      'gmb_impressions',
      'gmb_clicks',
      'gmb_leads_calls',
      'gmb_spend',
      'gmb_estimated_conversion_leads',
      'google_ads_impressions',
      'google_ads_clicks',
      'google_ads_leads_calls',
      'google_ads_spend',
      'google_ads_estimated_conversion_leads',
      'meta_ads_impressions',
      'meta_ads_clicks',
      'meta_ads_leads_calls',
      'meta_ads_spend',
      'meta_ads_estimated_conversion_leads',
      'linkedin_ads_impressions',
      'linkedin_ads_clicks',
      'linkedin_ads_leads_calls',
      'linkedin_ads_spend',
      'linkedin_ads_estimated_conversion_leads',
      'instagram_impressions',
      'instagram_clicks',
      'instagram_leads_calls',
      'instagram_spend',
      'instagram_estimated_conversion_leads',
      'facebook_impressions',
      'facebook_clicks',
      'facebook_leads_calls',
      'facebook_spend',
      'facebook_estimated_conversion_leads',
      'youtube_impressions',
      'youtube_clicks',
      'youtube_leads_calls',
      'youtube_spend',
      'youtube_estimated_conversion_leads',
      'linkedin_organic_impressions',
      'linkedin_organic_clicks',
      'linkedin_organic_leads_calls',
      'linkedin_organic_spend',
      'linkedin_organic_estimated_conversion_leads',
      'twitter_x_impressions',
      'twitter_x_clicks',
      'twitter_x_leads_calls',
      'twitter_x_spend',
      'twitter_x_estimated_conversion_leads',
    ],
    'Google Business Profile': [
      'profile_name',
      'location',
      'search_impressions',
      'maps_impressions',
      'calls',
      'website_clicks',
      'est_conversion_leads',
      'bookings',
      'posts_published',
      'photos_added',
      'new_reviews',
      'review_replies',
    ],
    'Google Business Profile Dashboard': [
      'top_search_keyword_1',
      'searches_1',
      'optimization_done_1',
      'top_search_keyword_2',
      'searches_2',
      'optimization_done_2',
      'top_search_keyword_3',
      'searches_3',
      'optimization_done_3',
      'top_search_keyword_4',
      'searches_4',
      'optimization_done_4',
      'top_search_keyword_5',
      'searches_5',
      'optimization_done_5',
      'top_search_keyword_6',
      'searches_6',
      'optimization_done_6',
    ],
    'Google Ads': [
      'active_campaigns',
      'impressions',
      'clicks',
      'ctr',
      'spend',
      'conversions_leads',
      'cost_per_lead',
      'avg_cpc',
      'calls',
      'keywords_optimized',
    ],
    'Google Ads Dashboard': [
      'campaign',
      'impr',
      'clicks',
      'conv',
      'spend',
      'cpl',
    ],
    'YouTube': [
      'subscribers',
      'new_subscribers',
      'impressions',
      'impression_ctr',
      'watch_time_hours',
      'avg_view_duration',
      'videos_published',
      'shorts_published',
      'likes_shares',
      'top_video_views',
    ],
    'YouTube Dashboard': ['insights_next_actions'],
    'Facebook': [
      'page_followers',
      'new_followers',
      'impressions_reach_views',
      'three_second_views',
      'one_minute_views',
      'watch_time',
      'engagement',
      'posts_published',
      'videos_reels',
      'stories',
    ],
    'Facebook Dashboard': ['insights_next_actions'],
    'Meta Ads': [
      'active_campaigns',
      'reach_impressions',
      'frequency',
      'est_conversion_leads',
      'ctr',
      'cpm',
      'spend',
      'leads',
      'cost_per_lead',
      'whatsapp_messages',
      'video_views',
    ],
    'Meta Ads Dashboard': [
      'campaign_ad_set',
      'reach',
      'clicks',
      'leads',
      'spend',
      'cpl',
    ],
    'Instagram': [
      'followers',
      'new_followers',
      'views',
      'interactions',
      'accounts_engaged',
      'followers_percentage',
      'non_followers_percentage',
      'impressions_reach_views',
      'engagement',
      'posts_published',
      'reels_published',
      'stories',
    ],
    'Instagram Dashboard': ['insights_next_actions'],
    'LinkedIn': [
      'followers',
      'new_followers',
      'impressions',
      'engagement_rate',
      'reposts',
      'clicks',
      'posts_published',
    ],
    'LinkedIn Dashboard': ['insights_next_actions'],
    'LinkedIn Ads': [
      'active_campaigns',
      'leads',
      'impressions',
      'cost_per_lead',
      'clicks',
      'est_conversion_leads',
      'ctr',
      'engagements',
      'avg_cpc',
      'video_views',
      'cpm',
      'spend',
    ],
    'LinkedIn Ads Dashboard': [
      'campaign_group_campaign',
      'impr',
      'clicks',
      'leads',
      'spend',
      'cpl',
    ],
    'Google Analytics Dashboard': [
      'active_users',
      'new_users',
      'sessions',
      'engaged_sessions',
      'engagement_rate',
      'conversions',
      'event_count',
      'total_revenue',
    ],
    'Google Search Console Dashboard': [
      'clicks',
      'impressions',
      'average_ctr',
      'average_position',
    ],
    'Twitter / X': [
      'followers',
      'posts_published',
      'new_followers',
      'impressions',
      'engagement_rate',
      'engagements',
      'profile_visits',
      'link_clicks',
    ],
    'Twitter / X Dashboard': ['insights_next_actions'],
    'Creatives Published': [
      'posters_static_posts',
      'posters_static_posts_vs_last_month',
      'carousels',
      'carousels_vs_last_month',
      'reels_short_videos',
      'reels_short_videos_vs_last_month',
      'long_videos',
      'long_videos_vs_last_month',
      'ad_creatives',
      'ad_creatives_vs_last_month',
      'stories',
      'stories_vs_last_month',
      'best_creative_platform',
      'best_creative_reach_views',
      'best_creative_engagement',
    ],
    'Next Month Plan': [
      'gmb_gbp_action',
      'gmb_gbp_owner',
      'gmb_gbp_due',
      'google_ads_action',
      'google_ads_owner',
      'google_ads_due',
      'meta_ads_action',
      'meta_ads_owner',
      'meta_ads_due',
      'linkedin_ads_action',
      'linkedin_ads_owner',
      'linkedin_ads_due',
      'instagram_action',
      'instagram_owner',
      'instagram_due',
      'facebook_action',
      'facebook_owner',
      'facebook_due',
      'youtube_action',
      'youtube_owner',
      'youtube_due',
      'linkedin_organic_action',
      'linkedin_organic_owner',
      'linkedin_organic_due',
      'twitter_x_action',
      'twitter_x_owner',
      'twitter_x_due',
      'creatives_action',
      'creatives_owner',
      'creatives_due',
      'approvals_inputs',
      'remarks',
    ],
  };
  static String get apiBaseUrl => ApiConfig.baseUrl;
  final picker = ImagePicker();
  final Map<String, List<XFile>> uploads = {};
  final Map<String, XFile> creativeShowcaseUploads = {};
  // Posters often arrive with names such as instagram_offer.png. Remember the
  // inferred channel so a familiar provider logo is shown without extra work.
  final Map<String, String> creativeShowcaseProviders = {};
  final Map<String, XFile> _templateScreenshotValues = {};
  // Reading and base64-encoding a large dashboard image for every keystroke
  // was the main reason the report form felt stuck. Cache it once, and keep
  // the existing saved binary source untouched during text-only autosaves.
  final Map<XFile, Future<String>> _imageBase64Cache = {};
  bool _draftImagesDirty = true;
  // A shared draft may be reopened from "New report" even though the backend
  // correctly found an existing workspace. Never let that transient empty UI
  // overwrite the saved dashboards/posters before restoration completes.
  bool _allowSavingEmptyImageCollection = false;
  int _draftImageGeneration = 0;
  int _draftDataVersion = 1;
  Map<String, dynamic>? _draftSaveBaseData;
  final Map<String, Map<String, String>> metrics = {};
  final Map<String, Map<String, String>> ocrMetrics = {};
  final Map<String, Set<String>> hiddenFields = {};
  final Map<String, Set<String>> manualFields = {};
  final Map<String, String> notes = {};
  final Map<String, String> coverEdits = {};
  final Set<XFile> manuallyAssignedImages = <XFile>{};
  // Explains why each screenshot was assigned (for example, the active
  // browser URL), so users can confirm multi-tab screenshots easily.
  final Map<XFile, String> _detectionHints = <XFile, String>{};
  // Table dashboard pages start with one row. Employees add further rows only
  // when they need them; the template itself allows up to six.
  final Map<String, int> visibleTableRows = {};
  final reportService = const FullReportService();
  late Future<Map<String, dynamic>?> _activeTemplateFuture;
  List<Map<String, dynamic>> _templateFields = const [];
  final Map<String, String> _templateFieldValues = {};
  int? _reportDraftId;
  String? _templateFieldsError;
  bool review = false, extracting = false;
  // Provider detection is a distinct step. Once it succeeds, keep the user on
  // the upload page so they can verify the assigned provider before opening
  // Preview/Edit; the next button then only navigates and never re-runs OCR.
  bool _providersDetected = false;
  bool _uploadsRead = false;
  // Preview/Edit view mode: false = form fields, true = the rendered PPTX template.
  bool _templateView = true;
  Future<List<Map<String, dynamic>>>? _templatePreviewFuture;
  List<Map<String, dynamic>> _templatePreviewSlides = const [];
  final _powerPointEdits = <String, String>{};
  final _powerPointLayout = <String, Map<String, double>>{};
  // Layout history is session-only. It provides PowerPoint-style Undo/Redo
  // without replaying stale edits after a shared draft is reopened.
  final _powerPointLayoutUndo = <Map<String, Map<String, double>>>[];
  final _powerPointLayoutRedo = <Map<String, Map<String, double>>>[];
  bool _powerPointLayoutDragActive = false;
  double _powerPointCanvasZoom = 1;
  String? _selectedPowerPointElementKey;
  // Internal review notes stay with this draft and let an employee call out a
  // slide-specific decision before the report reaches the approval queue.
  final Map<String, String> _slideComments = <String, String>{};
  // Page identifiers are the source PPTX slide numbers. They are persisted in
  // the draft and removed only from this report's generated deck; the shared
  // template remains unchanged.
  final Set<String> _deletedPowerPointSlideIds = <String>{};
  final Map<String, String> _deletedPowerPointSlideTitles = <String, String>{};
  Set<String>? _powerPointProviderSelection;
  bool _savingPowerPoint = false;
  bool _passingReport = false;
  bool _generatingNextMonthPlan = false;
  bool _savePowerPointAgain = false;
  bool _draftSaveScheduled = false;
  Completer<void>? _savePowerPointDone;
  Timer? _editPreviewTimer;
  Timer? _draftSaveTimer;
  DateTime? _lastDraftSavedAt;
  String? _draftSaveError;
  String? _restoredDraftSummary;
  int _selectedPowerPointSlideIndex = 0;
  String? extractingProvider;

  static const String _notProvided = '—';

  @override
  void dispose() {
    _approvalTimer?.cancel();
    _editPreviewTimer?.cancel();
    _draftSaveTimer?.cancel();
    super.dispose();
  }

  void _markDraftImagesChanged() {
    _draftImagesDirty = true;
    _allowSavingEmptyImageCollection = false;
    _draftImageGeneration += 1;
  }

  void _markDraftImagesRemoved() {
    _draftImagesDirty = true;
    _allowSavingEmptyImageCollection = true;
    _draftImageGeneration += 1;
  }

  bool get _hasLocalReportImages =>
      uploads.values.any((images) => images.isNotEmpty) ||
      creativeShowcaseUploads.isNotEmpty ||
      _templateScreenshotValues.isNotEmpty;

  Future<String> _base64ForImage(XFile image) => _imageBase64Cache.putIfAbsent(
    image,
    () async => base64Encode(await image.readAsBytes()),
  );

  Future<void> _persistDraftImageAsset(
    XFile image,
    String provider, {
    String? slot,
    String? creativeProvider,
  }) async {
    final draftId = _reportDraftId;
    if (draftId == null) {
      throw const FullReportException('The report draft is still opening. Please try again.');
    }
    await reportService.uploadReportDraftAsset(
      draftId: draftId,
      bytes: await image.readAsBytes(),
      fileName: image.name,
      mimeType: image.mimeType ?? 'image/jpeg',
      provider: _reportProviderKey(provider),
      slot: slot,
      creativeProvider: creativeProvider,
    );
  }

  String _providerLabelFromImageName(String filename) =>
      providerForName(filename)?.label ?? '';

  String? _dashboardFromImageName(String filename) =>
      providerForName(filename)?.dashboardPage;

  Map<String, dynamic> _draftMetadata(Map<String, dynamic> data) {
    final metadata = Map<String, dynamic>.from(data)
      ..remove('screenshots')
      ..remove('allScreenshots')
      ..remove('_storedDraftImages')
      ..remove('_draftDataVersion');
    // JSON round-tripping makes a detached snapshot for conflict merging;
    // this intentionally excludes image bytes above.
    return Map<String, dynamic>.from(jsonDecode(jsonEncode(metadata)) as Map);
  }

  // Mandatory, non-provider sections that always appear regardless of what the
  // admin assigned.
  static const _alwaysShownSections = <String>{
    'Creatives Published',
    'Creative Showcase',
    'Next Month Plan',
  };

  // Provider dashboards the admin assigned to this client (step 3/8: only
  // assigned providers). Derived from business['assignedTasks'] — each entry's
  // platform name is mapped to a dashboard section.
  List<dynamic> get _assignedTasks =>
      widget.business['assignedTasks'] as List? ?? const [];

  Set<String> get _assignedProviderDashboards => providersFromTaskNames(
    _assignedTasks,
  ).map((provider) => provider.dashboardPage).toSet();

  bool _canEditDashboard(String page) {
    if (widget.business['enforcePlatformOwnership'] != true) return true;
    final provider = providerByDashboardPage(page);
    return provider != null && _assignedProviderDashboards.contains(page);
  }

  // Providers shown as upload areas. Restricted to the admin-assigned providers
  // when any are recognized; otherwise falls back to all providers so the
  // workflow is never blocked by an unmapped assignment.
  List<String> get _visibleProviders {
    final assigned = _assignedProviderDashboards;
    if (assigned.isEmpty && widget.business['enforcePlatformOwnership'] != true)
      return providers;
    return providers
        .where((p) => assigned.contains(p) || _alwaysShownSections.contains(p))
        .toList();
  }

  List<String> get _dashboardProviders => _visibleProviders
      .where(
        (provider) =>
            !_alwaysShownSections.contains(provider) &&
            _canEditDashboard(provider),
      )
      .toList();

  List<String> get _uploadProviderSections => <String>[
    ..._visibleProviders,
    ...providers.where(
      (provider) =>
          !_visibleProviders.contains(provider) &&
          (uploads[provider]?.isNotEmpty ?? false),
    ),
    if (uploads[_needsProvider]?.isNotEmpty == true) _needsProvider,
  ];

  // Only screenshots uploaded through the general upload action need
  // provider detection. An image already in a named dashboard is assigned,
  // whether it was placed there manually or by a previous detection run.
  bool get _hasUnassignedScreenshots =>
      uploads[_needsProvider]?.isNotEmpty == true;

  bool get _hasAssignedDashboardUploads => uploads.entries.any(
    (entry) => entry.key != _needsProvider && entry.value.isNotEmpty,
  );

  String? _providerForDetection(dynamic detected) {
    final value = (detected?.toString() ?? '').toLowerCase().replaceAll(
      RegExp(r'[^a-z0-9]'),
      '',
    );
    if (value.isEmpty) return null;
    if (value.contains('googlebusinessprofile') ||
        value == 'gbp' ||
        value.contains('googlemybusiness')) {
      return 'Google Business Profile Dashboard';
    }
    if (value.contains('googlesearchconsole') || value == 'gsc') {
      return 'Google Search Console Dashboard';
    }
    if (value.contains('googleanalytics') || value == 'ga4') {
      return 'Google Analytics Dashboard';
    }
    if (value.contains('googleads') || value.contains('adwords')) {
      return 'Google Ads Dashboard';
    }
    if (value.contains('metaads')) return 'Meta Ads Dashboard';
    if (value.contains('linkedinads')) return 'LinkedIn Ads Dashboard';
    if (value.contains('linkedin')) return 'LinkedIn Dashboard';
    if (value.contains('instagram')) return 'Instagram Dashboard';
    if (value.contains('facebook')) return 'Facebook Dashboard';
    if (value.contains('youtube')) return 'YouTube Dashboard';
    if (value.contains('twitter') ||
        value == 'x' ||
        value.contains('xanalytics')) {
      return 'Twitter Dashboard';
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    _editingSubmissionId = int.tryParse(
      (widget.business['editSubmissionId'] ??
                  widget.business['reviseSubmissionId'])
              ?.toString() ??
          '',
    );
    final reports = widget.business['existingReports'];
    if (reports is List && widget.business['startFreshReport'] != true) {
      _historyReports = List<dynamic>.from(reports);
    }
    if (widget.business['startFreshReport'] == true)
      _continueFromHistory = true;
    _activeTemplateFuture = reportService.activeReportTemplate();
    unawaited(_loadTemplateFields());
    _approvalTimer = Timer.periodic(
      const Duration(seconds: 15),
      (_) => unawaited(_checkApproval()),
    );
  }

  Future<void> _refreshHistory() async {
    // Report history is an optional feature; if its backend route is not
    // available, a failed refresh must never turn a successful download into
    // an error. Swallow the failure and keep any previously loaded list.
    try {
      _historyReports = await reportService.clientReportHistory(
        companyName: widget.business['name']?.toString() ?? 'Client',
      );
    } catch (_) {
      // Leave _historyReports unchanged.
    }
  }

  void _removeDashboardImage(String provider, int index) {
    setState(() {
      final items = uploads[provider];
      if (items == null || index < 0 || index >= items.length) return;
      final removed = items.removeAt(index);
      manuallyAssignedImages.remove(removed);
      _detectionHints.remove(removed);
      if (items.isEmpty) uploads.remove(provider);
      _providersDetected = false;
      _uploadsRead = false;
    });
    _markDraftImagesRemoved();
    unawaited(_savePowerPoint(notifyUser: false));
  }

  Future<XFile?> _prepareReportImage(XFile source) async {
    try {
      final prepared = await DashboardImageNormalizer.prepare(source);
      if (prepared == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'This file could not be converted to a report image.',
              ),
            ),
          );
        }
        return null;
      }
      final validation = DashboardImageValidation.check(
        await prepared.readAsBytes(),
      );
      if (!validation.isValid) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Upload an image that can be prepared as JPEG, PNG, or WebP.',
              ),
            ),
          );
        }
        return null;
      }
      return prepared;
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'This image could not be prepared for report analysis.',
            ),
          ),
        );
      }
      return null;
    }
  }

  // Opens an uploaded screenshot full-screen so the employee can read it when
  // OCR could not identify or extract the provider, then pick the provider
  // manually from the dropdown.
  Future<void> _viewScreenshot(XFile file) async {
    final bytes = await file.readAsBytes();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => Dialog(
        insetPadding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AppBar(
              automaticallyImplyLeading: false,
              title: Text(file.name, overflow: TextOverflow.ellipsis),
              backgroundColor: Colors.white,
              foregroundColor: const Color(0xFF142F61),
              actions: [
                IconButton(
                  tooltip: 'Close',
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.pop(dialogContext),
                ),
              ],
            ),
            Flexible(
              child: InteractiveViewer(
                maxScale: 5,
                child: Image.memory(bytes, fit: BoxFit.contain),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _replaceDashboardImage(String provider, int index) async {
    final selected = await picker.pickImage(source: ImageSource.gallery);
    if (!mounted || selected == null) return;
    final file = await _prepareReportImage(selected);
    if (!mounted || file == null) return;
    setState(() {
      final items = uploads[provider];
      if (items == null || index < 0 || index >= items.length) return;
      final wasManuallyAssigned = manuallyAssignedImages.remove(items[index]);
      _detectionHints.remove(items[index]);
      items[index] = file;
      if (wasManuallyAssigned) manuallyAssignedImages.add(file);
      _providersDetected = false;
      _uploadsRead = false;
    });
    _markDraftImagesChanged();
    await _savePowerPoint(notifyUser: false);
  }

  void _moveDashboardImage(
    String source,
    String destination,
    int index, {
    bool manual = true,
  }) {
    if (source == destination) return;
    setState(() {
      final items = uploads[source];
      if (items == null || index < 0 || index >= items.length) return;
      final image = items.removeAt(index);
      if (items.isEmpty) uploads.remove(source);
      uploads.update(
        destination,
        (existing) => [...existing, image],
        ifAbsent: () => [image],
      );
      if (manual) {
        manuallyAssignedImages.add(image);
        _providersDetected = uploads[_needsProvider]?.isNotEmpty != true;
      } else {
        manuallyAssignedImages.remove(image);
      }
      _uploadsRead = false;
    });
    _markDraftImagesChanged();
    unawaited(_savePowerPoint(notifyUser: false));
  }

  Future<void> _uploadTemplate() async {
    final selected = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['pptx'],
      withData: true,
    );
    final file = selected?.files.single;
    if (file?.bytes == null || file == null) return;
    try {
      await reportService.uploadSharedReportTemplate(file.bytes!, file.name);
      _activeTemplateFuture = reportService.activeReportTemplate();
      _templatePreviewFuture = null;
      unawaited(_loadTemplateFields());
      if (review) _refreshTemplatePreview();
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Report template updated and activated.'),
          ),
        );
    } catch (error) {
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(error.toString())));
    }
  }

  Future<void> _addManualField(String provider, String source) async {
    final name = TextEditingController();
    final value = TextEditingController();
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Add field'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: name,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'Field name',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: value,
              decoration: const InputDecoration(
                labelText: 'Value',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(dialogContext, name.text.trim().isNotEmpty),
            child: const Text('Add field'),
          ),
        ],
      ),
    );
    if (result == true && mounted)
      setState(() {
        final field = name.text.trim();
        manualFields.putIfAbsent(provider, () => <String>{}).add(field);
        metrics.putIfAbsent(source, () => <String, String>{})[field] =
            value.text;
      });
    name.dispose();
    value.dispose();
  }

  Future<void> add(String provider) async {
    final files = await picker.pickMultiImage();
    if (!mounted || files.isEmpty) return;
    final accepted = <XFile>[];
    final assetProviders = <XFile, String>{};
    var rejectedUnsupported = 0;
    for (final file in files) {
      final prepared = await DashboardImageNormalizer.prepare(file);
      if (prepared == null ||
          !DashboardImageValidation.check(
            await prepared.readAsBytes(),
          ).isValid) {
        rejectedUnsupported += 1;
      } else {
        accepted.add(prepared);
      }
    }
    if (mounted && rejectedUnsupported > 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Some files could not be converted to a report image.'),
        ),
      );
    }
    if (accepted.isNotEmpty) {
      setState(() {
        for (final file in accepted) {
          // Bulk screenshots are usually named after their channel (for
          // example, Meta Ads Nov.png or Instagram Insights.jpg). Assign
          // those immediately and leave OCR only for genuinely unknown files.
          final filenameDashboard = provider == _needsProvider
              ? _dashboardFromImageName(file.name)
              : null;
          final target =
              filenameDashboard != null && _canEditDashboard(filenameDashboard)
              ? filenameDashboard
              : provider;
          uploads.update(
            target,
            (items) => [...items, file],
            ifAbsent: () => [file],
          );
          assetProviders[file] = target;
          _detectionHints.remove(file);
          if (provider == _needsProvider && target != _needsProvider) {
            _detectionHints[file] =
                'Provider assigned from file name: ${_providerLabelFromImageName(file.name)}';
          }
          // An image added from a specific dashboard's button already has a
          // provider. OCR should read its metrics, not ask for identification.
          if (provider != _needsProvider) manuallyAssignedImages.add(file);
        }
        _providersDetected = uploads[_needsProvider]?.isNotEmpty != true;
        _uploadsRead = false;
      });
    }
    if (accepted.isNotEmpty) {
      try {
        for (final file in accepted) {
          await _persistDraftImageAsset(file, assetProviders[file] ?? provider);
        }
        // The binary assets have already reached the server. Save only the
        // compact draft metadata; do not send the images through JSON again.
        _draftImagesDirty = false;
        _allowSavingEmptyImageCollection = false;
        await _savePowerPoint(notifyUser: false);
      } catch (error) {
        if (mounted) {
          setState(() => _draftSaveError = error.toString());
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Image was not saved: $error')),
          );
        }
      }
    }
  }

  Future<void> addCreativeShowcaseImage(String slot) async {
    if (creativeShowcaseUploads.containsKey(slot)) {
      final replace = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Image already uploaded'),
          content: Text(
            '$slot already has an image. Do you want to replace it?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Replace image'),
            ),
          ],
        ),
      );
      if (replace != true || !mounted) return;
    }
    final selected = await picker.pickImage(source: ImageSource.gallery);
    if (!mounted || selected == null) return;
    final file = await _prepareReportImage(selected);
    if (!mounted || file == null) return;
    setState(() {
      creativeShowcaseUploads[slot] = file;
      final provider = _providerLabelFromImageName(file.name);
      if (provider.isEmpty) {
        creativeShowcaseProviders.remove(slot);
      } else {
        creativeShowcaseProviders[slot] = provider;
      }
    });
    try {
      await _persistDraftImageAsset(
        file,
        'CREATIVE_SHOWCASE',
        slot: slot,
        creativeProvider: creativeShowcaseProviders[slot],
      );
      _draftImagesDirty = false;
      _allowSavingEmptyImageCollection = false;
      await _savePowerPoint(notifyUser: false);
    } catch (error) {
      if (mounted) {
        setState(() => _draftSaveError = error.toString());
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Poster was not saved: $error')),
        );
      }
    }
  }

  Future<void> addCreativeShowcaseImages() async {
    final selected = await picker.pickMultiImage();
    if (!mounted || selected.isEmpty) return;
    final availableSlots = creativeShowcaseSlots
        .where((slot) => !creativeShowcaseUploads.containsKey(slot))
        .toList();
    if (availableSlots.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'All poster slots are filled. Select a poster to replace it.',
          ),
        ),
      );
      return;
    }
    final prepared = <XFile>[];
    var skipped = 0;
    for (final image in selected) {
      final normalized = await DashboardImageNormalizer.prepare(image);
      if (normalized == null ||
          !DashboardImageValidation.check(
            await normalized.readAsBytes(),
          ).isValid) {
        skipped += 1;
      } else {
        prepared.add(normalized);
      }
    }
    final count = prepared.length < availableSlots.length
        ? prepared.length
        : availableSlots.length;
    if (count > 0) {
      setState(() {
        for (var index = 0; index < count; index += 1) {
          final slot = availableSlots[index];
          final image = prepared[index];
          creativeShowcaseUploads[slot] = image;
          final provider = _providerLabelFromImageName(image.name);
          if (provider.isEmpty) {
            creativeShowcaseProviders.remove(slot);
          } else {
            creativeShowcaseProviders[slot] = provider;
          }
        }
      });
      try {
        for (var index = 0; index < count; index += 1) {
          final slot = availableSlots[index];
          final image = prepared[index];
          await _persistDraftImageAsset(
            image,
            'CREATIVE_SHOWCASE',
            slot: slot,
            creativeProvider: creativeShowcaseProviders[slot],
          );
        }
        _draftImagesDirty = false;
        _allowSavingEmptyImageCollection = false;
        await _savePowerPoint(notifyUser: false);
      } catch (error) {
        if (mounted) {
          setState(() => _draftSaveError = error.toString());
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Some posters were not saved: $error')),
          );
        }
      }
    }
    if (!mounted) return;
    final messages = <String>[
      if (count > 0) '$count poster${count == 1 ? '' : 's'} added.',
      if (prepared.length > availableSlots.length)
        '${prepared.length - availableSlots.length} did not fit in the remaining slots.',
      if (skipped > 0)
        '$skipped file${skipped == 1 ? '' : 's'} could not be converted.',
    ];
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(messages.join(' '))));
  }

  void _removeCreativeShowcaseImage(String slot) {
    if (!creativeShowcaseUploads.containsKey(slot)) return;
    setState(() {
      creativeShowcaseUploads.remove(slot);
      creativeShowcaseProviders.remove(slot);
    });
    _markDraftImagesRemoved();
    unawaited(_savePowerPoint(notifyUser: false));
  }

  Future<Map<String, dynamic>> _readDashboardImage(
    XFile file,
    String provider, {
    bool detectOnly = false,
  }) async {
    final response = await http
        .post(
          Uri.parse('$apiBaseUrl/dashboard-ocr/read'),
          headers: {
            'Authorization': 'Bearer ${AuthSession.requireToken()}',
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'provider': provider,
            'detectOnly': detectOnly,
            // Detect only against the dashboards active for this client. The
            // server examines the full screenshot (logo plus all readable
            // text), but cannot assign an unrelated platform.
            'activeProviders': _dashboardProviders,
            'images': [
              {
                'base64': base64Encode(await file.readAsBytes()),
                'mimeType': file.mimeType ?? 'image/jpeg',
              },
            ],
          }),
        )
        .timeout(const Duration(seconds: 75));
    final decoded = response.body.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(response.body);
    final body = decoded is Map
        ? Map<String, dynamic>.from(decoded)
        : <String, dynamic>{};
    if (response.statusCode < 200 ||
        response.statusCode >= 300 ||
        body['success'] != true) {
      throw Exception(
        body['message']?.toString() ??
            'The dashboard-reading service did not return data.',
      );
    }
    return body;
  }

  // Brand logo for a dashboard-page provider name, or null when unknown.
  Widget? _providerLogo(String provider, {double size = 22}) {
    final match = providerByDashboardPage(provider);
    if (match == null) return null;
    return ProviderLogo(provider: match, size: size);
  }

  // Single multi-file upload: screenshots stage in "Needs provider", then
  // the detection action runs OCR to identify and place each provider.
  Future<void> _uploadScreenshots() => add(_needsProvider);

  Widget _posterGrid() => Card(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: SectionTitle(
                  title: 'Creative Showcase',
                  icon: Icons.collections_outlined,
                  subtitle:
                      '${creativeShowcaseUploads.length} of 8 posters uploaded',
                ),
              ),
              OutlinedButton.icon(
                onPressed: extracting ? null : addCreativeShowcaseImages,
                icon: const Icon(Icons.file_upload_outlined),
                label: const Text('Bulk upload'),
              ),
            ],
          ),
          const SizedBox(height: 12),
          GridView.extent(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            maxCrossAxisExtent: 170,
            mainAxisExtent: 115,
            mainAxisSpacing: 8,
            crossAxisSpacing: 8,
            children: [
              for (final slot in creativeShowcaseSlots)
                Column(
                  children: [
                    Expanded(
                      child: creativeShowcaseUploads[slot] != null
                          ? Stack(
                              fit: StackFit.expand,
                              children: [
                                InkWell(
                                  onTap: () => _viewScreenshot(
                                    creativeShowcaseUploads[slot]!,
                                  ),
                                  child: FutureBuilder<Uint8List>(
                                    future: creativeShowcaseUploads[slot]!
                                        .readAsBytes(),
                                    builder: (_, snapshot) => snapshot.hasData
                                        ? Image.memory(
                                            snapshot.data!,
                                            fit: BoxFit.cover,
                                            width: double.infinity,
                                          )
                                        : const Icon(Icons.image_outlined),
                                  ),
                                ),
                                if ((creativeShowcaseProviders[slot] ?? '')
                                    .isNotEmpty)
                                  Positioned(
                                    top: 6,
                                    right: 6,
                                    child: DecoratedBox(
                                      decoration: BoxDecoration(
                                        color: Colors.white.withValues(
                                          alpha: .92,
                                        ),
                                        borderRadius: BorderRadius.circular(16),
                                      ),
                                      child: Padding(
                                        padding: const EdgeInsets.all(5),
                                        child: ProviderLogo.fromName(
                                          creativeShowcaseProviders[slot],
                                          size: 18,
                                        ),
                                      ),
                                    ),
                                  ),
                                Positioned(
                                  left: 5,
                                  bottom: 5,
                                  child: Material(
                                    color: Colors.white.withValues(alpha: .92),
                                    borderRadius: BorderRadius.circular(18),
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(18),
                                      onTap: extracting
                                          ? null
                                          : () => addCreativeShowcaseImage(slot),
                                      child: const Padding(
                                        padding: EdgeInsets.all(6),
                                        child: Icon(Icons.edit_outlined, size: 17),
                                      ),
                                    ),
                                  ),
                                ),
                                Positioned(
                                  right: 5,
                                  bottom: 5,
                                  child: Material(
                                    color: Colors.white.withValues(alpha: .92),
                                    borderRadius: BorderRadius.circular(18),
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(18),
                                      onTap: extracting
                                          ? null
                                          : () => _removeCreativeShowcaseImage(slot),
                                      child: const Padding(
                                        padding: EdgeInsets.all(6),
                                        child: Icon(
                                          Icons.delete_outline,
                                          size: 17,
                                          color: Colors.red,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            )
                          : Center(
                              child: IconButton(
                                tooltip: 'Upload $slot',
                                onPressed: extracting
                                    ? null
                                    : () => addCreativeShowcaseImage(slot),
                                icon: const Icon(
                                  Icons.add_photo_alternate_outlined,
                                ),
                              ),
                            ),
                    ),
                    TextButton(
                      onPressed: extracting
                          ? null
                          : () => addCreativeShowcaseImage(slot),
                      child: Text(
                        creativeShowcaseUploads.containsKey(slot)
                            ? 'Replace $slot'
                            : slot,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ],
      ),
    ),
  );

  Widget _uploadBanner() {
    final assigned = _assignedProviderDashboards
        .map((p) => providerByDashboardPage(p))
        .whereType<ReportProvider>()
        .toList();
    final staged = uploads[_needsProvider]?.length ?? 0;
    ImageProvider<Object>? clientLogo;
    try {
      final encoded =
          (widget.business['companyLogoBase64'] ??
                  widget.business['logoBase64'])
              ?.toString();
      if (encoded != null && encoded.isNotEmpty) {
        clientLogo = MemoryImage(base64Decode(encoded));
      }
    } catch (_) {}

    final handlerGroups = <String, Map<String, dynamic>>{};
    void addHandler(
      dynamic roleValue,
      dynamic employeeValue,
      dynamic taskValue,
    ) {
      final role = roleValue?.toString().toLowerCase() ?? '';
      final isPageHandler = role.contains('page');
      final isAdsHandler = role.contains('ads');
      if (!isPageHandler && !isAdsHandler) return;

      final roleLabel = isPageHandler ? 'Page Handler' : 'Ads Handler';
      final employee = employeeValue?.toString().trim() ?? '';
      final group = handlerGroups.putIfAbsent(
        roleLabel.toLowerCase(),
        () => {'role': roleLabel, 'employees': <String>{}, 'tasks': <String>{}},
      );
      if (employee.isNotEmpty) {
        (group['employees'] as Set<String>).add(employee);
      }
      final task = taskValue?.toString().trim() ?? '';
      if (task.isNotEmpty) (group['tasks'] as Set<String>).add(task);
    }

    for (final rawHandler
        in (widget.business['assignedHandlers'] as List? ?? const [])
            .whereType<Map>()) {
      addHandler(
        '${rawHandler['role_key'] ?? ''} ${rawHandler['role'] ?? ''}',
        rawHandler['employee'] ?? rawHandler['employeeName'],
        rawHandler['task'] ?? rawHandler['name'],
      );
    }
    for (final rawTask
        in (widget.business['assignedTasks'] as List? ?? const [])
            .whereType<Map>()) {
      addHandler(
        '${rawTask['role_key'] ?? ''} ${rawTask['role'] ?? ''}',
        rawTask['employee'] ?? rawTask['employeeName'],
        rawTask['name'] ?? rawTask['task'] ?? rawTask['deliverables'],
      );
    }

    final month = widget.business['reportMonth']?.toString() ?? '';
    final year = widget.business['reportYear']?.toString() ?? '';
    final period = '$month / $year';
    final clientName = widget.business['name']?.toString() ?? 'Client';
    final initial = clientName.isEmpty ? 'C' : clientName[0].toUpperCase();

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: const Color(0xffdbe7f8)),
        boxShadow: const [
          BoxShadow(
            color: Color(0x120b2850),
            blurRadius: 24,
            offset: Offset(0, 10),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            height: 5,
            decoration: const BoxDecoration(
              gradient: ReportBrand.brandGradient,
              borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 56,
                      height: 56,
                      decoration: BoxDecoration(
                        color: const Color(0xfff1f6ff),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: const Color(0xffdbe7f8)),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: clientLogo == null
                          ? Center(
                              child: Text(
                                initial,
                                style: const TextStyle(
                                  color: ReportBrand.blue,
                                  fontSize: 24,
                                  fontWeight: FontWeight.w900,
                                ),
                              ),
                            )
                          : Image(image: clientLogo, fit: BoxFit.cover),
                    ),
                    const SizedBox(width: 11),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'CLIENT REPORT',
                            style: TextStyle(
                              color: ReportBrand.mutedOnLight,
                              fontSize: 9,
                              fontWeight: FontWeight.w900,
                              letterSpacing: 1,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            clientName,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: ReportBrand.navy,
                              fontSize: 15,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    const Tooltip(
                      message: 'GoDigital Reports',
                      child: GoDigitalLogo(size: 38, radius: 11, padding: 5),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      colors: [Color(0xfff2f7ff), Color(0xffeaf2ff)],
                    ),
                    borderRadius: BorderRadius.circular(13),
                    border: Border.all(color: const Color(0xffe0eafa)),
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.calendar_month_rounded,
                        color: ReportBrand.blue,
                        size: 18,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Reporting period  $period',
                          style: const TextStyle(
                            color: ReportBrand.navy,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xfff8fbff),
                    borderRadius: BorderRadius.circular(13),
                    border: Border.all(color: const Color(0xffe0eafa)),
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.folder_open_outlined,
                        color: ReportBrand.blue,
                        size: 18,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Draft #${_reportDraftId ?? 'new'} · ${_savingPowerPoint
                              ? 'Saving changes…'
                              : _draftSaveError != null
                              ? 'Save needs attention'
                              : 'Auto-save ready'}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: _draftSaveError != null
                                ? Colors.red.shade700
                                : ReportBrand.navy,
                            fontSize: 11.5,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                const Text(
                  'PAGE & ADS HANDLERS',
                  style: TextStyle(
                    color: ReportBrand.mutedOnLight,
                    fontSize: 9,
                    fontWeight: FontWeight.w900,
                    letterSpacing: .9,
                  ),
                ),
                const SizedBox(height: 7),
                if (handlerGroups.isEmpty)
                  const Text(
                    'No Page or Ads Handler assignments',
                    style: TextStyle(
                      color: ReportBrand.mutedOnLight,
                      fontSize: 11,
                    ),
                  )
                else
                  for (final group in handlerGroups.values)
                    Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(bottom: 7),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 9,
                      ),
                      decoration: BoxDecoration(
                        color: group['role'] == 'Page Handler'
                            ? const Color(0xfff0f6ff)
                            : const Color(0xfffff6ea),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: group['role'] == 'Page Handler'
                              ? const Color(0xffd6e6ff)
                              : const Color(0xffffe5c4),
                        ),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            group['role'] == 'Page Handler'
                                ? Icons.web_rounded
                                : Icons.campaign_rounded,
                            size: 16,
                            color: group['role'] == 'Page Handler'
                                ? const Color(0xff1769d2)
                                : const Color(0xffbd6900),
                          ),
                          const SizedBox(width: 7),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '${group['role']} · '
                                  '${(group['employees'] as Set<String>).isEmpty ? 'Unassigned' : (group['employees'] as Set<String>).join(', ')}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: ReportBrand.navy,
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                                if ((group['tasks'] as Set<String>).isNotEmpty)
                                  Text(
                                    (group['tasks'] as Set<String>).join(' • '),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: ReportBrand.mutedOnLight,
                                      fontSize: 10,
                                      height: 1.3,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                if (assigned.isNotEmpty) ...[
                  const SizedBox(height: 5),
                  const Text(
                    'ASSIGNED PLATFORMS',
                    style: TextStyle(
                      color: ReportBrand.mutedOnLight,
                      fontSize: 9,
                      fontWeight: FontWeight.w900,
                      letterSpacing: .9,
                    ),
                  ),
                  const SizedBox(height: 7),
                  Wrap(
                    spacing: 7,
                    runSpacing: 7,
                    children: assigned
                        .map(
                          (provider) => Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: provider.color.withValues(alpha: .09),
                              borderRadius: BorderRadius.circular(11),
                              border: Border.all(
                                color: provider.color.withValues(alpha: .35),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                ProviderLogo(provider: provider, size: 16),
                                const SizedBox(width: 6),
                                Text(
                                  provider.label,
                                  style: TextStyle(
                                    color: provider.color,
                                    fontSize: 10,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        )
                        .toList(),
                  ),
                ],
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.all(11),
                  decoration: BoxDecoration(
                    color: const Color(0xfff7faff),
                    borderRadius: BorderRadius.circular(13),
                    border: Border.all(color: const Color(0xffe5edf9)),
                  ),
                  child: const Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.info_outline_rounded,
                        size: 17,
                        color: ReportBrand.blue,
                      ),
                      SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Multiple browser tabs are okay. Keep the active dashboard URL and page title visible: detection prioritizes the active URL, then the logo and full-page text.',
                          style: TextStyle(
                            color: ReportBrand.mutedOnLight,
                            fontSize: 10.5,
                            height: 1.4,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: ReportBrand.blue,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 13),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    onPressed: extracting ? null : _uploadScreenshots,
                    icon: const Icon(Icons.cloud_upload_rounded, size: 19),
                    label: const Text(
                      'Upload screenshots',
                      style: TextStyle(fontWeight: FontWeight.w800),
                    ),
                  ),
                ),
                if (staged > 0 || _providersDetected) ...[
                  const SizedBox(height: 9),
                  Center(
                    child: Text(
                      _providersDetected
                          ? 'Providers detected. Check each assignment, then continue to preview.'
                          : '$staged screenshot${staged == 1 ? '' : 's'} awaiting detection',
                      style: const TextStyle(
                        color: ReportBrand.mutedOnLight,
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  void _continueToReportPreview() {
    setState(() => review = true);
    _scheduleDraftSave();
    _refreshTemplatePreview();
  }

  Future<void> detectScreenshotProviders() async {
    final files = List<XFile>.from(uploads[_needsProvider] ?? const <XFile>[]);
    if (files.isEmpty) return;
    setState(() {
      extracting = true;
      _uploadsRead = false;
    });
    final unresolved = <String>[];
    for (final file in files) {
      if (!mounted) return;
      setState(() => extractingProvider = _needsProvider);
      try {
        final body = await _readDashboardImage(file, '', detectOnly: true);
        final confidence =
            (body['provider_confidence'] as num?)?.toDouble() ?? 0;
        final detectedProvider = confidence >= .9
            ? _providerForDetection(body['detected_provider'])
            : null;
        final hint = body['detection_reason']?.toString().trim();
        if (hint != null && hint.isNotEmpty) _detectionHints[file] = hint;
        if (detectedProvider == null) {
          unresolved.add(file.name);
          continue;
        }
        if (!_canEditDashboard(detectedProvider)) {
          unresolved.add(file.name);
          _detectionHints[file] =
              'Detected provider is managed by another handler.';
          continue;
        }
        final index = uploads[_needsProvider]?.indexOf(file) ?? -1;
        if (index >= 0) {
          _moveDashboardImage(
            _needsProvider,
            detectedProvider,
            index,
            manual: false,
          );
        }
      } catch (error) {
        unresolved.add(file.name);
        _detectionHints[file] = error.toString();
      }
    }
    if (!mounted) return;
    final allAssigned = uploads[_needsProvider]?.isNotEmpty != true;
    setState(() {
      extracting = false;
      extractingProvider = null;
      _providersDetected = allAssigned;
    });
    _scheduleDraftSave();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          allAssigned
              ? 'Provider detection is complete. Continue to read the dashboard uploads.'
              : 'Some providers were not recognized. Assign them manually, then continue to read the uploads.',
        ),
      ),
    );
  }

  Future<void> readAllDashboardUploads() async {
    if (_hasUnassignedScreenshots) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Assign a provider to every screenshot before reading dashboard values.',
          ),
        ),
      );
      return;
    }
    final active = uploads.entries
        .where(
          (entry) =>
              _dashboardProviders.contains(entry.key) && entry.value.isNotEmpty,
        )
        .toList();
    if (active.isEmpty) return;
    setState(() => extracting = true);
    final failures = <String>[];
    for (final entry in active) {
      for (final file in List<XFile>.from(entry.value)) {
        if (!mounted) return;
        setState(() => extractingProvider = entry.key);
        try {
          final body = await _readDashboardImage(file, entry.key);
          final raw = body['metrics'];
          final extracted = raw is Map
              ? raw.map<String, String>(
                  (key, value) => MapEntry(key.toString(), value.toString()),
                )
              : <String, String>{};
          metrics[entry.key] = {...?metrics[entry.key], ...extracted};
          ocrMetrics[entry.key] = {...?ocrMetrics[entry.key], ...extracted};
          // OCR only writes what it can actually see. Every known report form
          // field is then made visible with an honest dash rather than a made
          // up value, so the employee can review one complete form quickly.
          _fillUnreadReportFields(entry.key);
          final rawText = body['raw_text']?.toString() ?? '';
          if (rawText.isNotEmpty) {
            notes[entry.key] = [
              if ((notes[entry.key] ?? '').isNotEmpty) notes[entry.key],
              rawText,
            ].whereType<String>().join('\n');
          }
        } catch (error) {
          failures.add('${file.name}: $error');
        }
      }
    }
    if (!mounted) return;
    setState(() {
      extracting = false;
      extractingProvider = null;
      _uploadsRead = true;
    });
    _scheduleDraftSave();
    if (failures.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Dashboard values were read. Continue to preview the report.',
          ),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'Some uploads could not be read: ${failures.first}. Continue to Preview/Edit to enter those values manually.',
          ),
        ),
      );
    }
  }

  void _fillUnreadReportFields(String dashboard) {
    final values = metrics.putIfAbsent(dashboard, () => <String, String>{});
    for (final page
        in previewPagesForDashboard[dashboard] ?? const <String>[]) {
      for (final field in _fieldsForPage(page)) {
        // This field is a constrained dropdown, where a dash is not a valid
        // choice. Leave it empty until the employee makes the real selection.
        if (field.startsWith('optimization_done_')) continue;
        if ((values[field] ?? '').trim().isEmpty) values[field] = _notProvided;
      }
    }
  }

  String _reportProviderKey(String value) {
    final name = value.toUpperCase().replaceAll(' DASHBOARD', '');
    if (name.contains('RANKING BY GMB')) return 'LOCAL_SEO';
    if (name.contains('GOOGLE ANALYTICS')) return 'GOOGLE_ANALYTICS';
    if (name.contains('GOOGLE SEARCH CONSOLE')) return 'GOOGLE_SEARCH_CONSOLE';
    if (name == 'META ADS') return 'META_ADS';
    if (name == 'LINKEDIN ADS') return 'LINKEDIN_ADS';
    if (name == 'TWITTER' || name == 'TWITTER / X') return 'TWITTER_X';
    return name.replaceAll(' ', '_');
  }

  /// Validates and assembles the full report payload shared by download and
  /// "Pass report" (approval submission). Returns null if the user aborts.
  Future<Map<String, dynamic>?> _assembleReportPayload({
    bool confirmOcrChanges = true,
    bool requireReportContent = true,
    bool includeImageBytes = true,
  }) async {
    Map<String, dynamic>? activeTemplate;
    try {
      activeTemplate = await _activeTemplateFuture;
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$error')));
      }
      return null;
    }
    final templateId = (activeTemplate?['id'] as num?)?.toInt();
    if (templateId == null || templateId < 1) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('An active PowerPoint report template is required.'),
          ),
        );
      }
      return null;
    }
    // This method awaits while encoding image files. Work from a detached
    // snapshot so another handler action, restore, or UI update cannot change
    // `uploads` during a map iteration (which previously blanked PPT preview
    // for some employees with a Concurrent modification exception).
    final uploadedSources = uploads.entries
        .map(
          (entry) => MapEntry<String, List<XFile>>(
            entry.key,
            List<XFile>.from(entry.value),
          ),
        )
        .toList(growable: false);
    final creativeSources = Map<String, XFile>.from(creativeShowcaseUploads);
    final creativeProviders = Map<String, String>.from(
      creativeShowcaseProviders,
    );
    final templateScreenshots = Map<String, XFile>.from(
      _templateScreenshotValues,
    );
    final changedValues = <String>[];
    for (final entry in ocrMetrics.entries) {
      final edited = metrics[entry.key] ?? const <String, String>{};
      for (final field in entry.value.keys) {
        final originalValue = entry.value[field]?.trim() ?? '';
        final previewValue = edited[field]?.trim() ?? '';
        if (originalValue != previewValue) {
          changedValues.add('${entry.key}: ${field.replaceAll('_', ' ')}');
        }
      }
    }
    if (confirmOcrChanges && changedValues.isNotEmpty && mounted) {
      final proceed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Preview values changed'),
          content: Text(
            'These values no longer match the uploaded image OCR: ${changedValues.take(8).join(', ')}${changedValues.length > 8 ? ' and more' : ''}. Continue with the edited Preview/Edit values?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Go back'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Use edited values'),
            ),
          ],
        ),
      );
      if (proceed != true) return null;
    }
    final now = DateTime.now();
    final businessId =
        widget.business['id'] ?? widget.business['businessId'] ?? 0;
    final clientId = int.tryParse(businessId.toString());
    final reportMonth =
        int.tryParse(widget.business['reportMonth']?.toString() ?? '') ??
        now.month;
    final reportYear =
        int.tryParse(widget.business['reportYear']?.toString() ?? '') ??
        now.year;
    final populated = metrics.entries
        .where(
          (entry) => entry.value.values.any((value) => value.trim().isNotEmpty),
        )
        .toList();
    if (requireReportContent &&
        populated.isEmpty &&
        _powerPointEdits.isEmpty &&
        uploadedSources.every((entry) => entry.value.isEmpty) &&
        creativeSources.isEmpty &&
        templateScreenshots.isEmpty) {
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Enter at least one report value or add a dashboard image before downloading.',
            ),
          ),
        );
      return null;
    }
    // Keep a complete, unfiltered copy for autosave. Platform selection is a
    // PowerPoint-view choice, not a request to discard other dashboard or
    // poster uploads from the employee's draft.
    final allScreenshots = <Map<String, String>>[];
    if (includeImageBytes) {
      for (final entry in uploadedSources) {
        // These uploads are OCR sources only. Their template pages have no
        // image placeholder, so never export their original screenshots.
        if (entry.key == 'Creatives Published' ||
            entry.key == 'Next Month Plan')
          continue;
        for (final image in entry.value) {
          allScreenshots.add(<String, String>{
            'provider': _reportProviderKey(entry.key),
            'bytesBase64': await _base64ForImage(image),
            'mimeType': image.mimeType ?? 'image/jpeg',
            'originalFilename': image.name,
          });
        }
      }
      for (final slot in creativeShowcaseSlots) {
        final image = creativeSources[slot];
        if (image == null) continue;
        allScreenshots.add(<String, String>{
          'provider': 'CREATIVE_SHOWCASE',
          'slot': slot,
          if ((creativeProviders[slot] ?? '').isNotEmpty)
            'creativeProvider': creativeProviders[slot]!,
          'bytesBase64': await _base64ForImage(image),
          'mimeType': image.mimeType ?? 'image/jpeg',
          'originalFilename': image.name,
        });
      }
      for (final entry in templateScreenshots.entries) {
        final provider = entry.key.replaceFirst(RegExp(r'^screenshot:'), '');
        if (provider.isEmpty) continue;
        allScreenshots.add(<String, String>{
          'provider': provider,
          'bytesBase64': await _base64ForImage(entry.value),
          'mimeType': entry.value.mimeType ?? 'image/jpeg',
          'originalFilename': entry.value.name,
        });
      }
    }
    // This list alone may be narrowed for the PPT preview/export below.
    final screenshots = allScreenshots
        .map((image) => Map<String, String>.from(image))
        .toList();
    // A dashboard image is report content in its own right. Keep its provider
    // in the request even when OCR could not extract any editable metrics;
    // otherwise the template filter would remove the dashboard page before
    // the image can be placed on it.
    final includedProviders = <String>{
      ...populated.map((entry) => _reportProviderKey(entry.key)),
      ...uploadedSources
          .where(
            (entry) =>
                entry.key != 'Creatives Published' &&
                entry.key != 'Next Month Plan' &&
                entry.value.isNotEmpty,
          )
          .map((entry) => _reportProviderKey(entry.key)),
      if (creativeSources.isNotEmpty) 'CREATIVE_SHOWCASE',
      ...templateScreenshots.keys
          .map(
            (key) =>
                key.replaceFirst(RegExp(r'^screenshot:'), '').toUpperCase(),
          )
          .where((provider) => provider.isNotEmpty),
    };
    final chosenProviders = _powerPointProviderSelection;
    if (chosenProviders != null) {
      final dashboardKeys = providers.map(_reportProviderKey).toSet();
      final contentSections = _alwaysShownSections
          .map(_reportProviderKey)
          .toSet();
      bool excluded(String key) =>
          dashboardKeys.contains(key) &&
          !contentSections.contains(key) &&
          !chosenProviders.contains(key);
      includedProviders.removeWhere(excluded);
      includedProviders.addAll(chosenProviders);
      screenshots.removeWhere(
        (image) => excluded(image['provider']!.toUpperCase()),
      );
    }
    const insightSlides = <String, int>{
      'YouTube Dashboard': 11,
      'Facebook Dashboard': 13,
      'Instagram Dashboard': 18,
      'LinkedIn Dashboard': 20,
      'Twitter Dashboard': 25,
    };
    final slideEdits = <String, Map<String, String>>{};
    for (final entry in insightSlides.entries) {
      final insight =
          metrics[entry.key]?['insights_next_actions']?.trim() ?? '';
      if (insight.isNotEmpty) {
        slideEdits[entry.value.toString()] = {
          'Insights & next actions': insight,
        };
      }
    }
    // The dashboard-table pages have six editable rows. Preserve only cells
    // the employee actually filled, so blank rows stay blank in the export.
    void addTableEdits(
      String provider,
      int slide,
      Map<String, String> columns,
    ) {
      final values = metrics[provider] ?? const <String, String>{};
      final edits = <String, String>{};
      for (var row = 1; row <= 6; row++) {
        columns.forEach((metricKey, templateLabel) {
          final value = values['${metricKey}_$row']?.trim() ?? '';
          if (value.isNotEmpty) edits['$templateLabel $row'] = value;
        });
      }
      if (edits.isNotEmpty) slideEdits[slide.toString()] = edits;
    }

    addTableEdits('Google Business Profile Dashboard', 4, {
      'top_search_keyword': 'Top search keyword',
      'searches': 'Searches',
      'optimization_done': 'Optimization done',
    });
    addTableEdits('Google Ads Dashboard', 8, {
      'campaign': 'Campaign',
      'impr': 'Impr.',
      'clicks': 'Clicks',
      'conv': 'Conv.',
      'spend': 'Spend (₹)',
      'cpl': 'CPL (₹)',
    });
    addTableEdits('Meta Ads Dashboard', 15, {
      'campaign_ad_set': 'Campaign / Ad set',
      'reach': 'Reach',
      'clicks': 'Clicks',
      'leads': 'Leads',
      'spend': 'Spend (₹)',
      'cpl': 'CPL (₹)',
    });
    addTableEdits('LinkedIn Ads Dashboard', 22, {
      'campaign_group_campaign': 'Campaign group / Campaign',
      'impr': 'Impr.',
      'clicks': 'Clicks',
      'leads': 'Leads',
      'spend': 'Spend (₹)',
      'cpl': 'CPL (₹)',
    });
    addTableEdits('Creatives Published', 26, {
      'best_creative': 'Best creative',
      'platform': 'Platform',
      'reach_views': 'Reach / Views',
      'engagement': 'Engagement',
    });
    // Mandatory, non-dashboard pages use friendly field ids in the editor;
    // translate them to the exact template labels before exporting.
    const channelNames = <String, String>{
      'gmb': 'GMB / GBP',
      'google_ads': 'Google Ads',
      'meta_ads': 'Meta Ads',
      'linkedin_ads': 'LinkedIn Ads',
      'instagram': 'Instagram',
      'facebook': 'Facebook',
      'youtube': 'YouTube',
      'linkedin_organic': 'LinkedIn',
      'twitter_x': 'Twitter / X',
    };
    const channelFields = <String, String>{
      'impressions': 'impressions',
      'clicks': 'clicks',
      'leads_calls': 'leads / calls',
      'spend': 'spend (₹)',
      'estimated_conversion_leads': 'estimated conversion leads',
    };
    // Dashboard OCR values feed the Channel Summary automatically. Any value
    // entered in the Channel Summary form deliberately wins over OCR.
    final channelSummaryValues = <String, String>{
      ..._channelSummaryValues(),
      ...(metrics['Channel Summary'] ?? const <String, String>{}),
    };
    final summaryEdits = <String, String>{};
    channelSummaryValues.forEach((key, value) {
      for (final channel in channelNames.entries) {
        final prefix = '${channel.key}_';
        if (!key.startsWith(prefix)) continue;
        final field = channelFields[key.substring(prefix.length)];
        if (field != null && value.trim().isNotEmpty)
          summaryEdits['${channel.value} $field'] = value;
      }
    });
    if (summaryEdits.isNotEmpty) slideEdits['2'] = summaryEdits;
    const creativeCards = <String, String>{
      'posters_static_posts': 'POSTERS / STATIC POSTS',
      'carousels': 'CAROUSELS',
      'reels_short_videos': 'REELS / SHORT VIDEOS',
      'long_videos': 'LONG VIDEOS',
      'ad_creatives': 'AD CREATIVES',
      'stories': 'STORIES',
    };
    final creativeEdits = <String, String>{};
    (metrics['Creatives Published'] ?? const <String, String>{}).forEach((
      key,
      value,
    ) {
      final label = creativeCards[key];
      if (label != null && value.trim().isNotEmpty)
        creativeEdits[label] = value;
    });
    if (creativeEdits.isNotEmpty)
      slideEdits['26'] = {...(slideEdits['26'] ?? {}), ...creativeEdits};
    const planNames = <String, String>{
      'gmb_gbp': 'GMB / GBP',
      'google_ads': 'Google Ads',
      'meta_ads': 'Meta Ads',
      'linkedin_ads': 'LinkedIn Ads',
      'instagram': 'Instagram',
      'facebook': 'Facebook',
      'youtube': 'YouTube',
      'linkedin_organic': 'LinkedIn',
      'twitter_x': 'Twitter / X',
      'creatives': 'Creatives',
    };
    final planEdits = <String, String>{};
    (metrics['Next Month Plan'] ?? const <String, String>{}).forEach((
      key,
      value,
    ) {
      for (final plan in planNames.entries) {
        if (!key.startsWith('${plan.key}_') || value.trim().isEmpty) continue;
        final suffix = key.substring(plan.key.length + 1);
        if (suffix == 'action')
          planEdits['${plan.value} action planned'] = value;
        if (suffix == 'owner') planEdits['${plan.value} owner'] = value;
        if (suffix == 'due') planEdits['${plan.value} due'] = value;
      }
      if (key == 'approvals_inputs' && value.trim().isNotEmpty)
        planEdits['Approvals & inputs needed'] = value;
      if (key == 'remarks' && value.trim().isNotEmpty)
        planEdits['Remarks'] = value;
    });
    if (planEdits.isNotEmpty) slideEdits['28'] = planEdits;
    final gmbValues =
        metrics['Google Business Profile Dashboard'] ??
        metrics['Google Business Profile'] ??
        const <String, String>{};
    String firstGmbValue(List<String> keys, String fallback) => keys
        .map((key) => gmbValues[key]?.trim() ?? '')
        .firstWhere((value) => value.isNotEmpty, orElse: () => fallback);
    final profileName = firstGmbValue(const [
      'profile_name',
      'profile',
      'business_name',
    ], widget.business['name']?.toString().trim() ?? '');
    final location = firstGmbValue(const [
      'location',
      'address',
      'business_location',
    ], widget.business['address']?.toString().trim() ?? '');
    final payload = <String, dynamic>{
      'businessId': businessId.toString(),
      if (clientId != null && clientId > 0) 'clientId': clientId,
      'templateId': templateId,
      if (_reportDraftId != null) 'draftId': _reportDraftId,
      if (_editingSubmissionId != null) 'submissionId': _editingSubmissionId,
      'clientName': widget.business['name']?.toString() ?? 'Client',
      if ((coverEdits['FILE NAME'] ?? '').trim().isNotEmpty)
        'fileName': coverEdits['FILE NAME']!.trim(),
      'periodLabel': '$reportYear-${reportMonth.toString().padLeft(2, '0')}',
      'filePeriod': '$reportYear-${reportMonth.toString().padLeft(2, '0')}',
      'dateRange': (coverEdits['DATE RANGE'] ?? '').trim().isNotEmpty
          ? coverEdits['DATE RANGE']!.trim()
          : 'Overall',
      'reportMonth': reportMonth,
      'reportYear': reportYear,
      'reportTemplate': 'EMPLOYEE_ADMIN',
      // Keep the user's platform selection even when every metric field is
      // blank, so the summary and next-month-plan tables still show its row.
      'selectedProviders': includedProviders.toList(),
      'workflowState': <String, String>{
        'stage': review ? 'report' : 'dashboard_uploads',
        'view': _templateView ? 'powerpoint' : 'form',
        'providersDetected': _providersDetected.toString(),
        'uploadsRead': _uploadsRead.toString(),
      },
      'providerProgress': <Map<String, String>>[
        for (final provider in _dashboardProviders)
          (() {
            final providerMetrics =
                metrics[provider] ?? const <String, String>{};
            final hasValues = providerMetrics.values.any(
              (value) => value.trim().isNotEmpty,
            );
            final hasScreenshots = uploads[provider]?.isNotEmpty ?? false;
            return <String, String>{
              'provider': _reportProviderKey(provider),
              'status': hasValues
                  ? 'values entered'
                  : hasScreenshots
                  ? 'uploaded'
                  : 'not started',
            };
          })(),
      ],
      'powerPointEdits': Map<String, String>.from(_powerPointEdits),
      'powerPointLayout': <String, Map<String, double>>{
        for (final entry in _powerPointLayout.entries) entry.key: entry.value,
      },
      'slideComments': <String, String>{
        for (final entry in _slideComments.entries)
          if (entry.value.trim().isNotEmpty) entry.key: entry.value.trim(),
      },
      'deletedSlideIds': _deletedPowerPointSlideIds.toList(),
      'deletedSlideTitles': Map<String, String>.from(
        _deletedPowerPointSlideTitles,
      ),
      'manualFields': <String, List<String>>{
        for (final entry in manualFields.entries)
          entry.key: entry.value.toList(),
      },
      'powerPointEditTemplateId': templateId,
      if (chosenProviders != null)
        'powerPointProviderSelection': chosenProviders.toList(),
      // A provider can be reviewed on screen without being exported. Only
      // providers with at least one entered value get report pages.
      'providers': includedProviders
          .map(
            (provider) => {
              'provider': provider,
              'connectionStatus': 'SCREENSHOT',
            },
          )
          .toList(),
      // Keep the exact Preview/Edit values as explicit overrides. The
      // exporter applies these after OCR/source metrics, so an employee edit
      // can never be replaced by an older extracted value.
      'snapshots': populated
          .where(
            (entry) =>
                includedProviders.contains(_reportProviderKey(entry.key)),
          )
          .map(
            (entry) => {
              'provider': _reportProviderKey(entry.key),
              'metrics': {
                ...entry.value,
                'export_overrides': Map<String, String>.from(entry.value),
              },
            },
          )
          .toList(),
      'templateFields': <String, String>{
        ...channelSummaryValues,
        if (profileName.isNotEmpty) 'profile_name': profileName,
        if (location.isNotEmpty) 'location': location,
        ..._templateFieldValues,
      },
      'screenshots': screenshots,
      'allScreenshots': allScreenshots,
      'slide_edits': slideEdits,
      'cover_edits': coverEdits,
      if (widget.business['companyLogoBase64'] != null)
        'companyLogo': {
          'bytesBase64': widget.business['companyLogoBase64'],
          'mimeType': widget.business['companyLogoMimeType'] ?? 'image/png',
        },
    };
    return payload;
  }

  Future<List<Map<String, dynamic>>> _loadTemplatePreview() async {
    final payload = await _assembleReportPayload(
      confirmOcrChanges: false,
      requireReportContent: false,
    );
    if (payload == null) {
      throw StateError('Unable to prepare the report template preview.');
    }
    final slides = await reportService.previewReportSlides(payload);
    if (mounted) {
      // Earlier editor builds allowed any invisible text shape on a dashboard
      // to be dragged. Those saved offsets produce empty blue boxes. A slide
      // with metric cards now accepts layout only for real card keys.
      var removedLegacyTextLayouts = false;
      for (final slide in slides) {
        final slideId = slide['sourceSlideId']?.toString();
        final rawCards = slide['metricCards'];
        if (slideId == null || rawCards is! List || rawCards.isEmpty) continue;
        final cardKeys = rawCards
            .whereType<Map>()
            .map((card) => card['key']?.toString())
            .whereType<String>()
            .toSet();
        final prefix = '$slideId:';
        final before = _powerPointLayout.length;
        _powerPointLayout.removeWhere(
          (key, _) => key.startsWith(prefix) && !cardKeys.contains(key),
        );
        removedLegacyTextLayouts = removedLegacyTextLayouts ||
            before != _powerPointLayout.length;
      }
      _templatePreviewSlides = slides;
      _applySavedPowerPointEditsToFields(slides);
      if (removedLegacyTextLayouts) _scheduleDraftSave();
    }
    return slides;
  }

  void _applySavedPowerPointEditsToFields(List<Map<String, dynamic>> slides) {
    for (final slide in slides) {
      for (final rawElement in (slide['elements'] as List? ?? const [])) {
        if (rawElement is! Map) continue;
        final key = rawElement['key']?.toString();
        final binding = rawElement['binding'];
        final editedValue = key == null ? null : _powerPointEdits[key];
        if (editedValue == null || binding is! Map) continue;
        final mappedBinding = Map<String, dynamic>.from(binding);
        var value = editedValue;
        if (mappedBinding['type']?.toString() == 'cover') {
          final field = mappedBinding['field']?.toString().toUpperCase();
          const labels = <String>[
            'CLIENT / BRAND',
            'REPORT MONTH',
            'DATE RANGE',
            'PREPARED BY',
          ];
          if (labels.contains(field)) {
            value = value
                .replaceFirst(
                  RegExp('^\\s*${field!}\\s*', caseSensitive: false),
                  '',
                )
                .trim();
          }
        }
        _applyPowerPointBinding(mappedBinding, value);
      }
    }
  }

  void _refreshTemplatePreview() {
    if (!mounted) return;
    setState(() => _templatePreviewFuture = _loadTemplatePreview());
  }

  Future<void> _generateNextMonthPlan() async {
    if (_generatingNextMonthPlan) return;
    if (!_uploadsRead && _hasAssignedDashboardUploads) {
      await readAllDashboardUploads();
      if (!mounted || !_uploadsRead) return;
    }
    final snapshots = <Map<String, dynamic>>[
      for (final entry in metrics.entries)
        if (_dashboardProviders.contains(entry.key) &&
            (uploads[entry.key]?.isNotEmpty ?? false) &&
            (entry.value.values.any((value) => value.trim().isNotEmpty) ||
                (notes[entry.key] ?? '').trim().isNotEmpty))
          <String, dynamic>{
            'provider': entry.key,
            'metrics': Map<String, String>.from(entry.value),
            if ((notes[entry.key] ?? '').trim().isNotEmpty)
              'dashboard_text': notes[entry.key],
          },
    ];
    if (snapshots.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Read at least one uploaded dashboard before generating suggestions.',
          ),
        ),
      );
      return;
    }
    setState(() => _generatingNextMonthPlan = true);
    try {
      final plan = await reportService.generateNextMonthPlan(
        businessId:
            (widget.business['id'] ?? widget.business['businessId'] ?? '')
                .toString(),
        snapshots: snapshots,
      );
      if (!mounted) return;
      final nextMonthPlan = metrics.putIfAbsent(
        'Next Month Plan',
        () => <String, String>{},
      );
      for (final entry in plan.entries) {
        final key = entry.key.toString();
        final value = entry.value?.toString().trim() ?? '';
        if (value.isEmpty) continue;
        // Suggestions fill empty action fields. Existing employee edits remain
        // intact, and the generated values still use the normal report save path.
        if (key.endsWith('_action') &&
            (nextMonthPlan[key] ?? '').trim().isNotEmpty)
          continue;
        nextMonthPlan[key] = value;
      }
      _scheduleDraftSave();
      _refreshTemplatePreview();
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Suggestions were added to Next Month Plan.'),
        ),
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not generate suggestions: $error')),
        );
      }
    } finally {
      if (mounted) setState(() => _generatingNextMonthPlan = false);
    }
  }

  void _scheduleDraftSave() {
    if (_loadingReport || _reportLocked) return;
    _draftSaveTimer?.cancel();
    if (mounted) setState(() => _draftSaveScheduled = true);
    _draftSaveTimer = Timer(
      const Duration(milliseconds: 850),
      () => unawaited(_savePowerPoint(notifyUser: false)),
    );
  }

  void _updateReportFormValue(
    Map<String, String> sectionValues,
    String field,
    String value,
  ) {
    void applyValue() {
      sectionValues[field] = value;
      // Keep the PowerPoint overlay bound to the same value as the form.
      for (final slide in _templatePreviewSlides) {
        for (final rawElement in (slide['elements'] as List? ?? const [])) {
          if (rawElement is! Map) continue;
          final binding = rawElement['binding'];
          if (binding is! Map) continue;
          if (binding['field']?.toString() != field) continue;
          final type = binding['type']?.toString();
          var applies =
              (type == 'cover' && identical(sectionValues, coverEdits)) ||
              (type == 'summary' &&
                  identical(sectionValues, metrics['Channel Summary'])) ||
              (type == 'template' &&
                  identical(sectionValues, _templateFieldValues));
          if (type == 'metric') {
            final page = _bindingProviderPage(
              binding['provider']?.toString() ?? '',
            );
            applies = page != null && identical(sectionValues, metrics[page]);
          }
          if (!applies) continue;
          final key = rawElement['key']?.toString();
          if (key == null) continue;
          var displayValue = value;
          if (type == 'cover') {
            final label = binding['field']?.toString().toUpperCase() ?? '';
            final original = rawElement['value']?.toString() ?? '';
            if (original.toUpperCase().startsWith('$label ')) {
              displayValue = '$label $value';
            }
          }
          _powerPointEdits[key] = displayValue;
        }
      }
    }

    if (mounted) {
      setState(applyValue);
    } else {
      applyValue();
    }
    _scheduleDraftSave();
  }

  String? _bindingProviderPage(String provider) {
    if (provider == 'CREATIVES_PUBLISHED') return 'Creatives Published';
    if (provider == 'CREATIVES') return 'Creatives Published';
    if (provider == 'LOCAL_SEO')
      return 'Google Business Profile Ranking by GMB Dashboard';
    if (provider == 'NEXT_MONTH_PLAN') return 'Next Month Plan';
    final detected = _providerForDetection(provider);
    if (detected != null) return detected;
    const pages = <String, String>{
      'GOOGLE_BUSINESS_PROFILE': 'Google Business Profile Dashboard',
      'GOOGLE_ADS': 'Google Ads Dashboard',
      'META_ADS': 'Meta Ads Dashboard',
      'LINKEDIN_ADS': 'LinkedIn Ads Dashboard',
      'INSTAGRAM': 'Instagram Dashboard',
      'FACEBOOK': 'Facebook Dashboard',
      'YOUTUBE': 'YouTube Dashboard',
      'LINKEDIN': 'LinkedIn Dashboard',
      'TWITTER_X': 'Twitter Dashboard',
    };
    return pages[provider.toUpperCase()];
  }

  void _applyPowerPointBinding(Map<String, dynamic> binding, String value) {
    final type = binding['type']?.toString();
    final field = binding['field']?.toString();
    if (field == null || field.isEmpty) return;
    if (type == 'cover') {
      coverEdits[field] = value;
    } else if (type == 'template') {
      _templateFieldValues[field] = value;
    } else if (type == 'summary') {
      metrics.putIfAbsent('Channel Summary', () => <String, String>{})[field] =
          value;
      manualFields.putIfAbsent('Channel Summary', () => <String>{}).add(field);
    } else if (type == 'metric') {
      final page = _bindingProviderPage(binding['provider']?.toString() ?? '');
      if (page != null) {
        metrics.putIfAbsent(page, () => <String, String>{})[field] = value;
        final section = _formSectionForPage(page);
        if (section != null) {
          manualFields.putIfAbsent(section, () => <String>{}).add(field);
          hiddenFields[section]?.remove(field);
        }
      }
    }
  }

  String? _formSectionForPage(String page) {
    if (page == 'Creatives Published') return 'Creatives Published';
    if (page == 'Next Month Plan') return page;
    if (page == 'Google Business Profile Ranking by GMB Dashboard') return page;
    if (page == 'Google Business Profile Dashboard')
      return 'Google Business Profile';
    if (page.endsWith(' Dashboard')) return page.substring(0, page.length - 10);
    return null;
  }

  Future<void> _saveTemplateFieldValues(Map<String, String> values) async {
    if (_reportLocked || _loadingReport) return;
    if (_editingSubmissionId != null) {
      setState(() => _templateFieldValues.addAll(values));
      await _savePowerPoint();
      if (mounted && !_reportLocked) _refreshTemplatePreview();
      return;
    }
    final draftId = _reportDraftId;
    if (draftId == null) {
      final message =
          _templateFieldsError ??
          'This client does not have a saved report draft.';
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(message)));
      }
      return;
    }
    final pageOrders = <String, dynamic>{
      for (final field in _templateFields.where(
        (field) => field['field_type'] == 'text',
      ))
        _templateFieldKey(field['field_key']): field['page_order'],
    };
    final fields = values.entries
        .map(
          (entry) => <String, dynamic>{
            'label': entry.key,
            'value': entry.value,
            'templatePageId': pageOrders[entry.key],
          },
        )
        .toList();
    try {
      await reportService.saveReportDraftFields(
        draftId: draftId,
        fields: fields,
      );
      if (!mounted) return;
      setState(() {
        _templateFieldValues
          ..clear()
          ..addAll(values);
      });
      final includeImageBytes =
          _draftImagesDirty &&
          (_hasLocalReportImages || _allowSavingEmptyImageCollection);
      final reportData = await _assembleReportPayload(
        confirmOcrChanges: false,
        requireReportContent: false,
        includeImageBytes: includeImageBytes,
      );
      if (reportData == null) {
        throw StateError('Unable to prepare the report draft for saving.');
      }
      final saved = await reportService.saveReportDraftData(
        draftId: draftId,
        reportData: reportData,
        dataVersion: _draftDataVersion,
        baseReportData: _draftSaveBaseData,
        preserveSavedImages: !includeImageBytes,
      );
      _draftDataVersion =
          int.tryParse(saved['dataVersion']?.toString() ?? '') ??
          _draftDataVersion + 1;
      _draftSaveBaseData = _draftMetadata(reportData);
      _draftImagesDirty = false;
      _allowSavingEmptyImageCollection = false;
      if (!mounted) return;
      setState(() {
        _lastDraftSavedAt = DateTime.now();
        _draftSaveError = null;
      });
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Report draft saved.')));
      if (review && _templateView) _refreshTemplatePreview();
    } catch (error) {
      if (mounted) {
        setState(() {
          _draftSaveError = error
              .toString()
              .replaceFirst(RegExp(r'^Exception:\s*'), '')
              .trim();
        });
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$error')));
      }
    }
  }

  Future<void> _editTemplateFields() async {
    if (_templateFieldsError != null && _templateFields.isEmpty) {
      await _loadTemplateFields();
    }
    if (!mounted) return;
    final editableFields = _templateFields
        .where((field) => field['field_type'] == 'text')
        .toList();
    if (editableFields.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            _templateFieldsError ??
                'This PPTX has no {{field_key}} text placeholders to edit.',
          ),
        ),
      );
      return;
    }
    final values = Map<String, String>.from(_templateFieldValues);
    final visibleKeys = editableFields
        .map((field) => _templateFieldKey(field['field_key']))
        .toSet();
    final save = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('Edit client template fields'),
          content: SizedBox(
            width: 580,
            height: 480,
            child: Column(
              children: [
                const Text(
                  'These values are saved for this client and report month. '
                  'The master PPTX is unchanged.',
                ),
                const SizedBox(height: 12),
                Expanded(
                  child: ListView(
                    children: editableFields.map((field) {
                      final key = _templateFieldKey(field['field_key']);
                      if (!visibleKeys.contains(key)) {
                        return const SizedBox.shrink();
                      }
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: TextFormField(
                          key: ValueKey('template_field_$key'),
                          initialValue: values[key] ?? '',
                          maxLines: 3,
                          decoration: InputDecoration(
                            labelText: '${field['label'] ?? key}  ({{$key}})',
                            border: const OutlineInputBorder(),
                            suffixIcon: IconButton(
                              tooltip: 'Clear this client field',
                              icon: const Icon(Icons.delete_outline_rounded),
                              onPressed: () => setDialogState(() {
                                values.remove(key);
                                visibleKeys.remove(key);
                              }),
                            ),
                          ),
                          onChanged: (value) => values[key] = value,
                        ),
                      );
                    }).toList(),
                  ),
                ),
                if (visibleKeys.length < editableFields.length)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: () => setDialogState(() {
                        final next = editableFields
                            .map(
                              (field) => _templateFieldKey(field['field_key']),
                            )
                            .firstWhere((key) => !visibleKeys.contains(key));
                        visibleKeys.add(next);
                        values.putIfAbsent(next, () => '');
                      }),
                      icon: const Icon(Icons.add_rounded),
                      label: const Text('Add field'),
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    if (save == true) {
      await _saveTemplateFieldValues({
        for (final key in visibleKeys) key: values[key] ?? '',
      });
    }
  }

  void previewReport() {
    setState(() => _templateView = true);
    _refreshTemplatePreview();
    _scheduleDraftSave();
  }

  Future<void> downloadReport(String format, {bool keepReview = false}) async {
    _draftSaveTimer?.cancel();
    await _savePowerPoint(notifyUser: false);
    final payload = await _assembleReportPayload();
    if (payload == null || !mounted) return;
    try {
      await reportService.downloadDocument(payload: payload, format: format);
      await _refreshHistory();
      if (mounted && !keepReview) {
        setState(() {
          review = false;
          _continueFromHistory = false;
        });
      }
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '${format.toUpperCase()} report downloaded and saved to history.',
            ),
          ),
        );
    } catch (error) {
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(error.toString())));
    }
  }

  /// Downloads the current draft as an editable PowerPoint working copy.
  /// Browsers cannot safely launch native desktop programs, so the employee
  /// opens the downloaded PPTX in Microsoft PowerPoint or LibreOffice.
  Future<void> _downloadEditablePowerPoint() async {
    if (_savingPowerPoint || _loadingReport) return;
    _draftSaveTimer?.cancel();
    await _savePowerPoint(notifyUser: false);
    if (!mounted) return;
    final draftId = _reportDraftId;
    if (draftId == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Save this report draft once before downloading it.'),
        ),
      );
      return;
    }
    try {
      await reportService.downloadDraft(
        draftId: draftId,
        clientName: widget.business['name']?.toString() ?? 'Client',
        filePeriod: _defaultReportMonthLabel,
        format: 'pptx',
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Editable PPTX downloaded. Open it in PowerPoint or LibreOffice.',
          ),
        ),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not download editable PPTX: $error')),
      );
    }
  }

  /// Submits the report for admin approval. Employees can download an editable
  /// PPTX working copy, while the client-facing approved export stays locked.
  Future<void> passReport() async {
    if (_passingReport || _loadingReport || _reportLocked) return;
    _draftSaveTimer?.cancel();
    if (_savingPowerPoint) await _savePowerPointDone?.future;
    if (!mounted) return;
    final approvedForSubmission = await _showQualityCheck(forSubmission: true);
    if (!approvedForSubmission || !mounted) return;
    setState(() => _passingReport = true);
    try {
      final payload = await _assembleReportPayload();
      if (payload == null || !mounted) return;
      // Submission stores this complete current payload and marks the draft
      // submitted, so the same image data does not need a second save first.
      final submissionId = await reportService.submitForApproval(payload);
      _editingSubmissionId = submissionId;
      if (mounted) {
        showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Sent for approval'),
            content: Text(
              'The report is now Pending in the admin approval queue and Draft Reports. You can edit it until approved. Downloads unlock after approval; the approved report is read-only.',
            ),
            actions: [
              FilledButton(
                onPressed: () {
                  Navigator.pop(ctx);
                  Navigator.of(context).pop(true);
                },
                child: const Text('Back to reports'),
              ),
            ],
          ),
        );
      }
    } catch (error) {
      _checkApprovalError(error);
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(error.toString())));
    } finally {
      if (mounted) setState(() => _passingReport = false);
    }
  }

  /// Returns the exact editable cells present on the report-template page.
  /// Table pages have six available rows; blank rows are simply omitted when
  /// the report is generated.
  List<String> _fieldsForPage(String page) {
    List<String> tableRows(List<String> columns, {int maximum = 6}) => [
      for (
        var row = 1;
        row <= (visibleTableRows[page] ?? 1).clamp(1, maximum);
        row++
      )
        for (final column in columns) '${column}_$row',
    ];
    switch (page) {
      case 'Google Business Profile Dashboard':
        return tableRows([
          'top_search_keyword',
          'searches',
          'optimization_done',
        ]);
      case 'Google Ads Dashboard':
        return tableRows([
          'campaign',
          'impr',
          'clicks',
          'conv',
          'spend',
          'cpl',
        ]);
      case 'Meta Ads Dashboard':
        return tableRows([
          'campaign_ad_set',
          'reach',
          'clicks',
          'leads',
          'spend',
          'cpl',
        ]);
      case 'LinkedIn Ads Dashboard':
        return tableRows([
          'campaign_group_campaign',
          'impr',
          'clicks',
          'leads',
          'spend',
          'cpl',
        ]);
      case 'Creatives Published':
        return [
          'posters_static_posts',
          'posters_static_posts_vs_last_month',
          'carousels',
          'carousels_vs_last_month',
          'reels_short_videos',
          'reels_short_videos_vs_last_month',
          'long_videos',
          'long_videos_vs_last_month',
          'ad_creatives',
          'ad_creatives_vs_last_month',
          'stories',
          'stories_vs_last_month',
          for (
            var row = 1;
            row <= (visibleTableRows[page] ?? 1).clamp(1, 3);
            row++
          ) ...[
            'best_creative_$row',
            'platform_$row',
            'reach_views_$row',
            'engagement_$row',
          ],
        ];
      default:
        return previewPageFields[page] ?? const <String>[];
    }
  }

  String _fieldLabel(String key) {
    final rowMatch = RegExp(r'^(.*)_(\d+)$').firstMatch(key);
    final normalised = rowMatch?.group(1) ?? key;
    final readable = labels[normalised] ?? normalised.replaceAll('_', ' ');
    return rowMatch == null ? readable : '$readable — row ${rowMatch.group(2)}';
  }

  bool _isExpandableTablePage(String page) => const <String>{
    'Google Business Profile Dashboard',
    'Google Ads Dashboard',
    'Meta Ads Dashboard',
    'LinkedIn Ads Dashboard',
    'Creatives Published',
  }.contains(page);

  int _maximumRowsForPage(String page) => page == 'Creatives Published' ? 3 : 6;

  Widget _clientWorkspaceHeader() {
    final clientName = widget.business['name']?.toString() ?? 'Client';
    final handlers = (widget.business['assignedHandlers'] as List? ?? const [])
        .whereType<Map>()
        .map((handler) => Map<String, dynamic>.from(handler))
        .where((handler) {
          final role = '${handler['role_key'] ?? ''} ${handler['role'] ?? ''}'
              .toLowerCase();
          return role.contains('page') || role.contains('ads');
        })
        .toList();
    final tasks = (widget.business['assignedTasks'] as List? ?? const [])
        .whereType<Map>()
        .map((task) => Map<String, dynamic>.from(task))
        .where((task) {
          final role = '${task['role_key'] ?? ''} ${task['role'] ?? ''}'
              .toLowerCase();
          return role.contains('page') || role.contains('ads');
        })
        .toList();
    ImageProvider<Object>? logo;
    try {
      final encoded =
          (widget.business['companyLogoBase64'] ??
                  widget.business['logoBase64'])
              ?.toString();
      if (encoded != null && encoded.isNotEmpty) {
        logo = MemoryImage(base64Decode(encoded));
      }
    } catch (_) {
      // A broken optional image must not block the report workspace.
    }
    return Card(
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 26, vertical: 22),
        child: Row(
          children: [
            Container(
              width: 76,
              height: 76,
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: const Color(0xffd7e5fb)),
                boxShadow: const [
                  BoxShadow(
                    color: Color(0x180866e8),
                    blurRadius: 16,
                    offset: Offset(0, 5),
                  ),
                ],
              ),
              clipBehavior: Clip.antiAlias,
              child: logo == null
                  ? const Icon(
                      Icons.business_rounded,
                      size: 36,
                      color: Color(0xff0866e8),
                    )
                  : Image(image: logo, fit: BoxFit.cover),
            ),
            const SizedBox(width: 18),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'CLIENT WORKSPACE',
                    style: TextStyle(
                      letterSpacing: 1.2,
                      fontSize: 10,
                      fontWeight: FontWeight.w900,
                      color: Color(0xff0866e8),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    clientName,
                    style: const TextStyle(
                      fontSize: 28,
                      fontWeight: FontWeight.w900,
                      color: Color(0xFF142F61),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Reports for ${widget.business['reportMonth']}/${widget.business['reportYear']}',
                    style: const TextStyle(
                      color: Color(0xFF405B8E),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (handlers.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 7,
                      children: handlers.map((handler) {
                        final role =
                            '${handler['role_key'] ?? ''} ${handler['role'] ?? ''}'
                                .toLowerCase();
                        final isPageHandler = role.contains('page');
                        final color = isPageHandler
                            ? const Color(0xff1769d2)
                            : const Color(0xffbd6900);
                        return Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 7,
                          ),
                          decoration: BoxDecoration(
                            color: color.withValues(alpha: .09),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: color.withValues(alpha: .25),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                isPageHandler
                                    ? Icons.web_rounded
                                    : Icons.campaign_rounded,
                                size: 16,
                                color: color,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                '${isPageHandler ? 'Page Handler' : 'Ads Handler'}: '
                                '${handler['employee'] ?? handler['employeeName'] ?? ''}',
                                style: TextStyle(
                                  color: color,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ],
                          ),
                        );
                      }).toList(),
                    ),
                  ],
                  if (tasks.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 7,
                      runSpacing: 7,
                      children: tasks.map((task) {
                        final role =
                            '${task['role_key'] ?? ''} ${task['role'] ?? ''}'
                                .toLowerCase();
                        final isPageHandler = role.contains('page');
                        final color = isPageHandler
                            ? const Color(0xff1769d2)
                            : const Color(0xffbd6900);
                        final taskName =
                            (task['name'] ??
                                    task['task'] ??
                                    task['deliverables'])
                                ?.toString()
                                .trim();
                        if (taskName == null || taskName.isEmpty) {
                          return const SizedBox.shrink();
                        }
                        return Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 6,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: color.withValues(alpha: .25),
                            ),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.checklist_rounded,
                                size: 15,
                                color: color,
                              ),
                              const SizedBox(width: 5),
                              Text(
                                '${isPageHandler ? 'Page' : 'Ads'} · $taskName',
                                style: TextStyle(
                                  color: color,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ],
                          ),
                        );
                      }).toList(),
                    ),
                  ],
                ],
              ),
            ),
            if (_canManageReports)
              IconButton(
                tooltip: 'Edit client profile',
                icon: const Icon(Icons.edit_outlined),
                onPressed: () async {
                  final controller = TextEditingController(text: clientName);
                  XFile? newLogo;
                  final saved = await showDialog<String>(
                    context: context,
                    builder: (dialogContext) => StatefulBuilder(
                      builder: (_, setDialogState) => AlertDialog(
                        title: const Text('Edit client profile'),
                        content: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            TextField(
                              controller: controller,
                              autofocus: true,
                              decoration: const InputDecoration(
                                labelText: 'Company name',
                                border: OutlineInputBorder(),
                              ),
                            ),
                            const SizedBox(height: 12),
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    newLogo == null
                                        ? 'Company logo'
                                        : 'New logo selected',
                                  ),
                                ),
                                TextButton.icon(
                                  onPressed: () async {
                                    final image = await picker.pickImage(
                                      source: ImageSource.gallery,
                                    );
                                    if (image != null)
                                      setDialogState(() => newLogo = image);
                                  },
                                  icon: const Icon(Icons.upload_outlined),
                                  label: Text(
                                    newLogo == null
                                        ? 'Upload logo'
                                        : 'Change logo',
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(dialogContext),
                            child: const Text('Cancel'),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.pop(
                              dialogContext,
                              controller.text.trim(),
                            ),
                            child: const Text('Save'),
                          ),
                        ],
                      ),
                    ),
                  );
                  controller.dispose();
                  if (saved != null && saved.isNotEmpty && mounted) {
                    if (newLogo != null) {
                      final bytes = base64Encode(await newLogo!.readAsBytes());
                      final mime = newLogo!.mimeType ?? 'image/png';
                      final response = await http.put(
                        Uri.parse('$apiBaseUrl/report-export/client-profile'),
                        headers: {
                          'Authorization':
                              'Bearer ${AuthSession.requireToken()}',
                          'Content-Type': 'application/json',
                        },
                        body: jsonEncode({
                          'companyName': saved,
                          'logoBase64': bytes,
                          'logoMimeType': mime,
                        }),
                      );
                      if (response.statusCode < 200 ||
                          response.statusCode >= 300) {
                        if (mounted)
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text('Unable to save the company logo.'),
                            ),
                          );
                        return;
                      }
                      widget.business['companyLogoBase64'] = bytes;
                      widget.business['companyLogoMimeType'] = mime;
                    }
                    setState(() => widget.business['name'] = saved);
                  }
                },
              ),
          ],
        ),
      ),
    );
  }

  Widget _historyReportTile(dynamic report) {
    final item = Map<String, dynamic>.from(report as Map);
    return Card(
      child: ListTile(
        leading: const Icon(Icons.description_outlined),
        title: Text(item['file_name']?.toString() ?? 'Client report'),
        subtitle: Text((item['file_format']?.toString() ?? '').toUpperCase()),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              icon: const Icon(Icons.download_outlined),
              tooltip: 'Download report',
              onPressed: () async {
                try {
                  await reportService.downloadClientHistoryItem(item);
                } catch (error) {
                  if (mounted)
                    ScaffoldMessenger.of(
                      context,
                    ).showSnackBar(SnackBar(content: Text(error.toString())));
                }
              },
            ),
            if (_canManageReports)
              IconButton(
                icon: const Icon(Icons.delete_outline),
                tooltip: 'Delete report',
                onPressed: () async {
                  final remove = await showDialog<bool>(
                    context: context,
                    builder: (dialogContext) => AlertDialog(
                      title: const Text('Delete report?'),
                      content: const Text(
                        'This permanently deletes the saved report.',
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(dialogContext, false),
                          child: const Text('Cancel'),
                        ),
                        FilledButton(
                          onPressed: () => Navigator.pop(dialogContext, true),
                          child: const Text('Delete'),
                        ),
                      ],
                    ),
                  );
                  if (remove != true) return;
                  try {
                    await reportService.deleteClientHistoryItem(item);
                    await _refreshHistory();
                    if (mounted) setState(() {});
                  } catch (error) {
                    if (mounted)
                      ScaffoldMessenger.of(
                        context,
                      ).showSnackBar(SnackBar(content: Text(error.toString())));
                  }
                },
              ),
          ],
        ),
      ),
    );
  }

  Map<String, String> _channelSummaryValues() {
    const sources = <String, List<String>>{
      'gmb': ['Google Business Profile Dashboard', 'Google Business Profile'],
      'google_ads': ['Google Ads Dashboard', 'Google Ads'],
      'meta_ads': ['Meta Ads Dashboard', 'Meta Ads'],
      'linkedin_ads': ['LinkedIn Ads Dashboard', 'LinkedIn Ads'],
      'instagram': ['Instagram Dashboard', 'Instagram'],
      'facebook': ['Facebook Dashboard', 'Facebook'],
      'youtube': ['YouTube Dashboard', 'YouTube'],
      'linkedin_organic': ['LinkedIn Dashboard', 'LinkedIn'],
      'twitter_x': ['Twitter Dashboard', 'Twitter / X'],
    };
    final result = <String, String>{};
    for (final entry in sources.entries) {
      final values = entry.value
          .map((source) => metrics[source] ?? const <String, String>{})
          .firstWhere(
            (source) => source.values.any((value) => value.trim().isNotEmpty),
            orElse: () => const <String, String>{},
          );
      String value(List<String> keys) => keys
          .map((key) => values[key] ?? '')
          .firstWhere((item) => item.trim().isNotEmpty, orElse: () => '');
      result['${entry.key}_impressions'] = value([
        'search_impressions',
        'impressions',
        'reach',
        'views',
      ]);
      result['${entry.key}_clicks'] = value([
        'website_clicks',
        'clicks',
        'link_clicks',
      ]);
      result['${entry.key}_leads_calls'] = value([
        'calls',
        'leads',
        'conversions',
        'conversions_leads',
      ]);
      result['${entry.key}_spend'] = value(['spend', 'cost']);
      result['${entry.key}_estimated_conversion_leads'] = value([
        'est_conversion_leads',
        'estimated_conversion_leads',
        'leads',
        'conversions',
        'conversions_leads',
        'estimated_leads',
      ]);
    }
    return result;
  }

  /// The report builder is commonly opened inside the report shell, which
  /// already shows a client name in its own top bar. This second app bar must
  /// still identify the workspace without repeating a vague "Clients Full
  /// Report" label or overflowing on a laptop/mobile-width viewport.
  Widget _reportWorkspaceAppBarTitle() {
    final clientName = widget.business['name']?.toString().trim() ?? 'Client';
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 355;
        return Row(
          children: [
            GoDigitalLogo(size: compact ? 30 : 34, radius: 9, padding: 5),
            SizedBox(width: compact ? 8 : 11),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    compact ? clientName : 'Client Report Workspace',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    compact
                        ? _defaultReportMonthLabel
                        : '$clientName · $_defaultReportMonthLabel',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: ReportBrand.mutedOnLight,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final wideHeader = MediaQuery.sizeOf(context).width >= 900;
    final appBar = AppBar(
      backgroundColor: Colors.white,
      foregroundColor: const Color(0xFF142F61),
      surfaceTintColor: Colors.white,
      elevation: 0,
      scrolledUnderElevation: 1,
      titleSpacing: 10,
      title: _reportWorkspaceAppBarTitle(),
      actions: [
        if (_canManageReports)
          Tooltip(
            message:
                'Manage versioned PowerPoint templates. Use {{field_key}} and {{SCREENSHOT:provider}} placeholders.',
            child: wideHeader
                ? TextButton.icon(
                    onPressed: _uploadTemplate,
                    icon: const Icon(Icons.upload_file_outlined),
                    label: const Text('Report template'),
                  )
                : IconButton(
                    onPressed: _uploadTemplate,
                    icon: const Icon(Icons.upload_file_outlined),
                  ),
          ),
        if (review && wideHeader)
          Padding(
            padding: const EdgeInsets.only(left: 4, right: 8),
            child: Center(child: _viewToggle()),
          ),
        const SizedBox(width: 6),
      ],
    );
    if (_reportLocked) {
      return Scaffold(
        appBar: appBar,
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.lock_outline, size: 42),
              const SizedBox(height: 12),
              const Text(
                'This report is approved and can no longer be edited.',
              ),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: const Text('Back to reports to preview or download'),
              ),
            ],
          ),
        ),
      );
    }
    if (_loadingReport ||
        (_templateFieldsError != null && _editingSubmissionId != null)) {
      return Scaffold(
        appBar: appBar,
        body: ReportWorkspace(
          child: Center(
            child: _templateFieldsError == null
                ? Container(
                    width: 310,
                    padding: const EdgeInsets.all(24),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: ReportBrand.cardBorder),
                      boxShadow: const [
                        BoxShadow(
                          color: ReportBrand.cardShadow,
                          blurRadius: 18,
                          offset: Offset(0, 8),
                        ),
                      ],
                    ),
                    child: const Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          width: 30,
                          height: 30,
                          child: CircularProgressIndicator(strokeWidth: 3),
                        ),
                        SizedBox(height: 16),
                        Text(
                          'Preparing report workspace',
                          style: TextStyle(fontWeight: FontWeight.w700),
                        ),
                        SizedBox(height: 6),
                        Text(
                          'Restoring saved dashboards and report fields…',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12,
                            color: ReportBrand.mutedOnLight,
                          ),
                        ),
                      ],
                    ),
                  )
                : Text(_templateFieldsError!),
          ),
        ),
      );
    }
    if (!_continueFromHistory && _historyReports.isNotEmpty)
      return Scaffold(
        appBar: appBar,
        body: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _clientWorkspaceHeader(),
              const SizedBox(height: 28),
              Text(
                'Client reports',
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              const SizedBox(height: 6),
              const Text(
                'Download or delete a saved report, or create a new one for this client.',
              ),
              const SizedBox(height: 12),
              Expanded(
                child: ListView(
                  children: _historyReports.map(_historyReportTile).toList(),
                ),
              ),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton.icon(
                  onPressed: () => setState(() => _continueFromHistory = true),
                  icon: const Icon(Icons.add),
                  label: const Text('New Report'),
                ),
              ),
            ],
          ),
        ),
      );
    final active = <String>[
      ...uploads.entries
          .where((item) => item.value.isNotEmpty)
          .map((item) => item.key),
      if (creativeShowcaseUploads.isNotEmpty) 'Creative Showcase',
    ];
    // The preview is intentionally image-driven: only the page(s) belonging
    // to an uploaded dashboard are shown. This avoids exposing unrelated
    // template fields for an employee to complete.
    // Cover is rendered separately, then Channel Summary, then only the
    // selected provider pages. Mandatory creative/plan pages come last.
    final previewPages = <String>['Channel Summary'];
    for (final dashboard in active) {
      for (final page
          in previewPagesForDashboard[dashboard] ?? const <String>[]) {
        if (!previewPages.contains(page)) previewPages.add(page);
      }
    }
    for (final page in mandatoryPreviewPages.where(
      (page) => page != 'Channel Summary',
    )) {
      if (!previewPages.contains(page)) previewPages.add(page);
    }
    return WillPopScope(
      onWillPop: () async {
        _draftSaveTimer?.cancel();
        await _savePowerPoint(notifyUser: false);
        return true;
      },
      child: Scaffold(
        appBar: appBar,
        backgroundColor: ReportBrand.bg,
        body: Padding(
          padding: const EdgeInsets.all(24),
          child: review
              ? SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (!wideHeader) ...[
                        Align(
                          alignment: Alignment.centerRight,
                          child: _viewToggle(),
                        ),
                        const SizedBox(height: 12),
                      ],
                      _templateView
                          ? _templatePreview()
                          : preview(previewPages),
                    ],
                  ),
                )
              : LayoutBuilder(
                  builder: (context, constraints) {
                    final wideLayout = constraints.maxWidth >= 1000;
                    final dashboardList = ListView(
                      padding: EdgeInsets.zero,
                      children: [
                        if (!wideLayout) ...[
                          _uploadBanner(),
                          const SizedBox(height: 18),
                          SectionTitle(
                            title: 'Dashboard uploads',
                            subtitle: _uploadStepSubtitle,
                            icon: Icons.dashboard_customize_rounded,
                          ),
                          const SizedBox(height: 12),
                        ],
                        ..._uploadProviderSections.map((provider) {
                          if (provider == 'Creative Showcase')
                            return _posterGrid();
                          if (provider == 'Creatives Published' ||
                              provider == 'Next Month Plan') {
                            return Card(
                              elevation: 0,
                              margin: const EdgeInsets.only(bottom: 12),
                              color: Colors.white,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(16),
                                side: const BorderSide(
                                  color: Color(0xffdce8fb),
                                ),
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: ListTile(
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                  vertical: 6,
                                ),
                                title: Text(
                                  provider,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w800,
                                    color: ReportBrand.navy,
                                  ),
                                ),
                                subtitle: Text(
                                  provider == 'Creatives Published'
                                      ? 'Enter completed creative work in Preview/Edit.'
                                      : 'Enter next month actions in Preview/Edit.',
                                ),
                                leading: Container(
                                  width: 42,
                                  height: 42,
                                  alignment: Alignment.center,
                                  decoration: BoxDecoration(
                                    color: const Color(0xfff1f7ff),
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(
                                      color: const Color(0xffdce8fb),
                                    ),
                                  ),
                                  child: const Icon(
                                    Icons.edit_note_rounded,
                                    color: ReportBrand.blue,
                                    size: 21,
                                  ),
                                ),
                              ),
                            );
                          }
                          final images = uploads[provider] ?? const <XFile>[];
                          return Card(
                            elevation: 0,
                            margin: const EdgeInsets.only(bottom: 12),
                            color: Colors.white,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(16),
                              side: const BorderSide(color: Color(0xffdce8fb)),
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: ExpansionTile(
                              initiallyExpanded: images.isNotEmpty,
                              shape: const Border(),
                              collapsedShape: const Border(),
                              tilePadding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 4,
                              ),
                              leading: Container(
                                width: 42,
                                height: 42,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: provider == _needsProvider
                                      ? const Color(0xfffff3e4)
                                      : const Color(0xfff1f7ff),
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(
                                    color: provider == _needsProvider
                                        ? const Color(0xffffd9a6)
                                        : const Color(0xffdce8fb),
                                  ),
                                ),
                                child: provider == _needsProvider
                                    ? const Icon(
                                        Icons.help_outline_rounded,
                                        color: Colors.orange,
                                      )
                                    : (_providerLogo(provider, size: 22) ??
                                          const Icon(
                                            Icons.dashboard_outlined,
                                            color: ReportBrand.blue,
                                          )),
                              ),
                              title: Text(
                                provider,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w800,
                                  color: ReportBrand.navy,
                                ),
                              ),
                              subtitle: Text(
                                provider != _needsProvider &&
                                        !_canEditDashboard(provider)
                                    ? 'Upload managed by the assigned handler'
                                    : provider == _needsProvider
                                    ? '${images.length} screenshot(s) need a provider selection.'
                                    : '${images.length} dashboard image(s) added • Any image size is accepted and prepared for OCR',
                              ),
                              trailing: provider == _needsProvider
                                  ? const Icon(
                                      Icons.warning_amber_rounded,
                                      color: Colors.orange,
                                    )
                                  : OutlinedButton.icon(
                                      onPressed: extracting
                                          ? null
                                          : !_canEditDashboard(provider)
                                          ? null
                                          : () => add(provider),
                                      icon: const Icon(
                                        Icons.add_photo_alternate_outlined,
                                      ),
                                      label: const Text('Add dashboard'),
                                    ),
                              children: [
                                for (
                                  var index = 0;
                                  index < images.length;
                                  index += 1
                                )
                                  ListTile(
                                    minLeadingWidth: 72,
                                    leading: SizedBox(
                                      width: 72,
                                      height: 50,
                                      child: ClipRRect(
                                        borderRadius: BorderRadius.circular(8),
                                        child: Material(
                                          color: const Color(0xffedf5ff),
                                          child: InkWell(
                                            onTap: () => _viewScreenshot(
                                              images[index],
                                            ),
                                            child: FutureBuilder<Uint8List>(
                                              future: images[index]
                                                  .readAsBytes(),
                                              builder: (_, snapshot) =>
                                                  snapshot.hasData
                                                  ? Image.memory(
                                                      snapshot.data!,
                                                      fit: BoxFit.cover,
                                                      filterQuality:
                                                          FilterQuality.low,
                                                    )
                                                  : const Center(
                                                      child: SizedBox.square(
                                                        dimension: 18,
                                                        child:
                                                            CircularProgressIndicator(
                                                              strokeWidth: 2,
                                                            ),
                                                      ),
                                                    ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    title: Text(images[index].name),
                                    subtitle: Text(
                                      manuallyAssignedImages.contains(
                                            images[index],
                                          )
                                          ? 'Provider selected manually'
                                          : _detectionHints[images[index]] ??
                                                (provider == _needsProvider
                                                    ? 'Waiting to identify the active browser page'
                                                    : 'Assigned to ${provider.replaceFirst(' Dashboard', '')}'),
                                    ),
                                    trailing: Wrap(
                                      spacing: 4,
                                      crossAxisAlignment:
                                          WrapCrossAlignment.center,
                                      children: [
                                        IconButton(
                                          tooltip: 'View screenshot',
                                          icon: const Icon(
                                            Icons.visibility_outlined,
                                          ),
                                          onPressed: () =>
                                              _viewScreenshot(images[index]),
                                        ),
                                        IconButton(
                                          tooltip: 'Replace image',
                                          icon: const Icon(
                                            Icons.refresh_rounded,
                                          ),
                                          onPressed: extracting
                                              ? null
                                              : () => _replaceDashboardImage(
                                                  provider,
                                                  index,
                                                ),
                                        ),
                                        if (_dashboardProviders.contains(
                                              provider,
                                            ) ||
                                            provider == _needsProvider)
                                          DropdownButton<String>(
                                            value: provider == _needsProvider
                                                ? null
                                                : provider,
                                            hint: const Text(
                                              'Move to provider',
                                            ),
                                            items: _dashboardProviders
                                                .map(
                                                  (option) =>
                                                      DropdownMenuItem<String>(
                                                        value: option,
                                                        child: Text(option),
                                                      ),
                                                )
                                                .toList(),
                                            onChanged: extracting
                                                ? null
                                                : (selected) {
                                                    if (selected == null)
                                                      return;
                                                    _moveDashboardImage(
                                                      provider,
                                                      selected,
                                                      index,
                                                    );
                                                  },
                                          ),
                                        IconButton(
                                          tooltip: 'Remove image',
                                          icon: const Icon(
                                            Icons.delete_outline,
                                          ),
                                          onPressed: extracting
                                              ? null
                                              : () => _removeDashboardImage(
                                                  provider,
                                                  index,
                                                ),
                                        ),
                                      ],
                                    ),
                                  ),
                              ],
                            ),
                          );
                        }),
                      ],
                    );
                    final hasUnassignedScreenshots = _hasUnassignedScreenshots;
                    final hasDashboardUploads = _hasAssignedDashboardUploads;
                    final needsDashboardRead =
                        hasDashboardUploads && !_uploadsRead;
                    final continueButton = FilledButton.icon(
                      onPressed: extracting
                          ? null
                          : hasUnassignedScreenshots
                          ? detectScreenshotProviders
                          : needsDashboardRead
                          ? readAllDashboardUploads
                          : _continueToReportPreview,
                      style: FilledButton.styleFrom(
                        backgroundColor: ReportBrand.blue,
                        foregroundColor: Colors.white,
                        elevation: 0,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 22,
                          vertical: 16,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                        textStyle: const TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 14,
                        ),
                      ),
                      icon: extracting
                          ? const SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : const Icon(Icons.arrow_forward_rounded),
                      label: Text(
                        extracting
                            ? extractingProvider == _needsProvider
                                  ? 'Detecting provider...'
                                  : 'Reading ${extractingProvider ?? 'dashboard'}...'
                            : hasUnassignedScreenshots
                            ? 'Detect providers'
                            : needsDashboardRead
                            ? 'Read uploaded dashboards'
                            : 'Continue to preview',
                      ),
                    );

                    if (wideLayout) {
                      return Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                SectionTitle(
                                  title: 'Dashboard uploads',
                                  subtitle: _uploadStepSubtitle,
                                  icon: Icons.dashboard_customize_rounded,
                                ),
                                const SizedBox(height: 14),
                                Expanded(child: dashboardList),
                                const SizedBox(height: 12),
                                Align(
                                  alignment: Alignment.centerLeft,
                                  child: continueButton,
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 20),
                          SizedBox(
                            width: 360,
                            child: SingleChildScrollView(
                              child: _uploadBanner(),
                            ),
                          ),
                        ],
                      );
                    }
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(child: dashboardList),
                        const SizedBox(height: 12),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: continueButton,
                        ),
                      ],
                    );
                  },
                ),
        ),
      ),
    );
  }

  // Cover strip of the providers actually used (uploaded a dashboard or has
  // extracted/entered values), each with its brand logo and a green tick.
  Widget _providersUsedStrip() {
    final used = _dashboardProviders
        .where(
          (p) =>
              (uploads[p]?.isNotEmpty ?? false) ||
              (metrics[p]?.isNotEmpty ?? false),
        )
        .toList();
    if (used.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Providers used',
            style: TextStyle(
              fontWeight: FontWeight.w800,
              color: Color(0xff0a3fb0),
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: used.map((p) {
              final rp = providerByDashboardPage(p);
              return Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(30),
                  border: Border.all(color: const Color(0xffcfe0f7)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (rp != null) ...[
                      ProviderLogo(provider: rp, size: 16),
                      const SizedBox(width: 6),
                    ],
                    Text(
                      rp?.label ?? p,
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: 6),
                    const Icon(
                      Icons.check_circle,
                      color: Color(0xff14b96b),
                      size: 16,
                    ),
                  ],
                ),
              );
            }).toList(),
          ),
        ],
      ),
    );
  }

  Widget _viewToggle() {
    Widget chip(
      String label,
      IconData icon,
      bool selected,
      VoidCallback onTap,
    ) => InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(9),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        decoration: BoxDecoration(
          color: selected ? const Color(0xff0866e8) : Colors.transparent,
          borderRadius: BorderRadius.circular(9),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 16,
              color: selected ? Colors.white : const Color(0xff52648a),
            ),
            const SizedBox(width: 7),
            Text(
              label,
              style: TextStyle(
                fontWeight: FontWeight.w700,
                fontSize: 12.5,
                color: selected ? Colors.white : const Color(0xff52648a),
              ),
            ),
          ],
        ),
      ),
    );
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: const Color(0xffEFF4FE),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xffD6E5FB)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          chip(
            'PowerPoint view',
            Icons.dashboard_customize_rounded,
            _templateView,
            () {
              setState(() => _templateView = true);
              _scheduleDraftSave();
              if (_templatePreviewSlides.isEmpty) _refreshTemplatePreview();
            },
          ),
          chip('Form view', Icons.list_alt_rounded, !_templateView, () {
            setState(() => _templateView = false);
            _scheduleDraftSave();
          }),
        ],
      ),
    );
  }

  Future<void> _savePowerPoint({bool notifyUser = true}) async {
    if (_reportLocked || _loadingReport) return;
    final draftId = _reportDraftId;
    if (draftId == null && _editingSubmissionId == null) return;
    if (_savingPowerPoint) {
      _savePowerPointAgain = true;
      await _savePowerPointDone?.future;
      return;
    }
    _savePowerPointDone = Completer<void>();
    setState(() {
      _savingPowerPoint = true;
      _draftSaveScheduled = false;
      _draftSaveError = null;
    });
    var mergedWithColleague = false;
    try {
      do {
        _savePowerPointAgain = false;
        final includeImageBytes =
            _draftImagesDirty &&
            (_hasLocalReportImages || _allowSavingEmptyImageCollection);
        final imageGeneration = _draftImageGeneration;
        final data = await _assembleReportPayload(
          confirmOcrChanges: false,
          requireReportContent: false,
          includeImageBytes: includeImageBytes,
        );
        if (data == null) return;
        if (_editingSubmissionId != null) {
          await reportService.updatePendingSubmission(
            _editingSubmissionId!,
            data,
            preserveSavedImages: !includeImageBytes,
          );
          if (imageGeneration == _draftImageGeneration) {
            _draftImagesDirty = false;
            _allowSavingEmptyImageCollection = false;
          }
        } else {
          final result = await reportService.saveReportDraftData(
            draftId: draftId!,
            reportData: data,
            dataVersion: _draftDataVersion,
            baseReportData: _draftSaveBaseData,
            preserveSavedImages: !includeImageBytes,
          );
          _draftDataVersion =
              int.tryParse(result['dataVersion']?.toString() ?? '') ??
              _draftDataVersion + 1;
          _draftSaveBaseData = _draftMetadata(data);
          mergedWithColleague = mergedWithColleague || result['merged'] == true;
          if (imageGeneration == _draftImageGeneration) {
            _draftImagesDirty = false;
            _allowSavingEmptyImageCollection = false;
          }
        }
      } while (_savePowerPointAgain);
      if (!mounted) return;
      setState(() {
        _lastDraftSavedAt = DateTime.now();
        _draftSaveError = null;
      });
      if (mergedWithColleague) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Saved safely. Recent changes from another handler were merged.',
            ),
          ),
        );
      } else if (notifyUser) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Report draft saved.')));
      }
    } catch (error) {
      _checkApprovalError(error);
      if (!mounted) return;
      setState(() {
        _draftSaveError = error
            .toString()
            .replaceFirst(RegExp(r'^Exception:\s*'), '')
            .trim();
      });
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('$error')));
    } finally {
      if (mounted) setState(() => _savingPowerPoint = false);
      _savingPowerPoint = false;
      _savePowerPointDone?.complete();
      _savePowerPointDone = null;
    }
  }

  Future<void> _choosePowerPointPlatforms() async {
    final options = <String, String>{
      for (final dashboard in _dashboardProviders)
        _reportProviderKey(dashboard): dashboard.replaceFirst(' Dashboard', ''),
    };
    final selected = <String>{
      ...?_powerPointProviderSelection,
      if (_powerPointProviderSelection == null)
        for (final name in {...uploads.keys, ...metrics.keys})
          if ((uploads[name]?.isNotEmpty ?? false) ||
              (metrics[name]?.values.any((value) => value.trim().isNotEmpty) ??
                  false))
            _reportProviderKey(name),
    }..retainAll(options.keys);
    final updated = await showDialog<Set<String>>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, updateDialog) => AlertDialog(
          title: const Text('Report platforms'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final platform in options.entries)
                  CheckboxListTile(
                    title: Text(platform.value),
                    value: selected.contains(platform.key),
                    onChanged: (checked) => updateDialog(() {
                      if (checked == true) {
                        selected.add(platform.key);
                      } else {
                        selected.remove(platform.key);
                      }
                    }),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, selected),
              child: const Text('Apply'),
            ),
          ],
        ),
      ),
    );
    if (updated == null || !mounted) return;
    _powerPointProviderSelection = updated;
    _scheduleDraftSave();
    _refreshTemplatePreview();
  }

  Future<void> _deletePowerPointSlide(Map<String, dynamic> slide) async {
    if (_templatePreviewSlides.length <= 1) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Keep at least one page in the report.')),
      );
      return;
    }
    final slideId = slide['sourceSlideId']?.toString();
    if (slideId == null || slideId.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('This PowerPoint page cannot be deleted.'),
        ),
      );
      return;
    }
    final title = slide['title']?.toString().trim().isNotEmpty == true
        ? slide['title'].toString().trim()
        : 'PowerPoint page';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete this page?'),
        content: Text(
          'Only "$title" will be removed from this report draft. The master PowerPoint template and other pages will not change.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton.icon(
            style: FilledButton.styleFrom(backgroundColor: Colors.red.shade700),
            onPressed: () => Navigator.pop(dialogContext, true),
            icon: const Icon(Icons.delete_outline),
            label: const Text('Delete page'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _deletedPowerPointSlideIds.add(slideId);
      _deletedPowerPointSlideTitles[slideId] = title;
      // A note belongs to the visible page. Do not send a comment for a page
      // that the employee has intentionally removed from this report draft.
      _slideComments.remove(slideId);
    });
    _scheduleDraftSave();
    _refreshTemplatePreview();
  }

  Future<void> _restorePowerPointSlide(String slideId) async {
    setState(() {
      _deletedPowerPointSlideIds.remove(slideId);
      _deletedPowerPointSlideTitles.remove(slideId);
    });
    _scheduleDraftSave();
    _refreshTemplatePreview();
  }

  Future<void> _powerPointImages() async {
    final target = await showDialog<String>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: const Text('Add or replace a report image'),
        children: [
          for (final dashboard in _dashboardProviders)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(dialogContext, dashboard),
              child: Text(dashboard),
            ),
          for (final slot in creativeShowcaseSlots)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(dialogContext, slot),
              child: Text(slot),
            ),
        ],
      ),
    );
    if (target == null || !mounted) return;
    await _replacePowerPointImage(target);
  }

  Future<void> _replacePowerPointImage(String target) async {
    if (creativeShowcaseSlots.contains(target)) {
      await addCreativeShowcaseImage(target);
    } else {
      final selected = await picker.pickImage(source: ImageSource.gallery);
      if (selected == null || !mounted) return;
      final file = await _prepareReportImage(selected);
      if (file == null || !mounted) return;
      setState(() {
        uploads[target] = [file, ...?uploads[target]?.skip(1)];
        _powerPointProviderSelection?.add(_reportProviderKey(target));
      });
      _markDraftImagesChanged();
      _scheduleDraftSave();
    }
    _refreshTemplatePreview();
  }

  Future<void> _editPowerPointElement(Map<String, dynamic> element) async {
    final imageProvider = element['target'] as String?;
    if (imageProvider != null) {
      final slot = creativeShowcaseSlots
          .where(
            (name) =>
                'CREATIVE_SHOWCASE_' + _reportProviderKey(name) ==
                imageProvider,
          )
          .firstOrNull;
      final dashboard = _providerForDetection(imageProvider);
      final target = slot ?? dashboard;
      if (target != null) await _replacePowerPointImage(target);
      return;
    }
    final key = element['key'] as String;
    final value = _powerPointEdits[key] ?? element['value']?.toString() ?? '';
    var changed = value;
    final updated = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Edit slide text'),
        content: TextFormField(
          autofocus: true,
          initialValue: value,
          maxLength: 4000,
          maxLines: 4,
          onChanged: (text) => changed = text,
          decoration: const InputDecoration(
            labelText: 'Text',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, changed),
            child: const Text('Apply'),
          ),
        ],
      ),
    );
    if (updated == null || updated == value || !mounted) return;
    // The cover cards are rendered from report fields (rather than their
    // visible PowerPoint text alone). Keep those source fields in sync with a
    // direct PowerPoint edit so the form and every export retain the value.
    const coverLabels = <String, String>{
      'DATE RANGE': 'DATE RANGE',
      'PREPARED BY': 'PREPARED BY',
      'REPORT MONTH': 'REPORT MONTH',
      'CLIENT / BRAND': 'CLIENT / BRAND',
    };
    for (final entry in coverLabels.entries) {
      if (!value.toUpperCase().contains(entry.key)) continue;
      final withoutLabel = updated
          .replaceFirst(RegExp(entry.key, caseSensitive: false), '')
          .trim();
      coverEdits[entry.value] = withoutLabel;
      break;
    }
    // Keep the edit in the in-memory report immediately, then persist it to
    // the draft as well. Refreshing the slide preview must never discard a
    // value the employee has just entered.
    final binding = element['binding'];
    var boundValue = updated;
    if (binding is Map && binding['type']?.toString() == 'cover') {
      final boundField = binding['field']?.toString().toUpperCase();
      for (final label in coverLabels.entries) {
        if (label.value != boundField) continue;
        boundValue = updated
            .replaceFirst(
              RegExp('^\\s*${label.key}\\s*', caseSensitive: false),
              '',
            )
            .trim();
        break;
      }
    }
    setState(() {
      _powerPointEdits[key] = updated;
      if (binding is Map) {
        _applyPowerPointBinding(Map<String, dynamic>.from(binding), boundValue);
      }
    });
    // Normal text is rendered as a local overlay. Metric cards are deliberately
    // rendered as one cropped visual object, so refresh just that preview
    // pipeline after editing to show the real updated card text immediately.
    final editedMetricCard = _templatePreviewSlides.any((slide) {
      final cards = slide['metricCards'] as List? ?? const [];
      return cards.whereType<Map>().any(
        (card) => card['key']?.toString() == key,
      );
    });
    _scheduleDraftSave();
    if (editedMetricCard) _refreshTemplatePreview();
  }

  Map<String, Map<String, double>> _powerPointLayoutSnapshot() => {
    for (final entry in _powerPointLayout.entries)
      entry.key: Map<String, double>.from(entry.value),
  };

  void _restorePowerPointLayout(Map<String, Map<String, double>> snapshot) {
    _powerPointLayout
      ..clear()
      ..addAll({
        for (final entry in snapshot.entries)
          entry.key: Map<String, double>.from(entry.value),
      });
  }

  void _recordPowerPointLayoutChange() {
    _powerPointLayoutUndo.add(_powerPointLayoutSnapshot());
    if (_powerPointLayoutUndo.length > 50) {
      _powerPointLayoutUndo.removeAt(0);
    }
    _powerPointLayoutRedo.clear();
  }

  void _beginPowerPointLayoutDrag() {
    if (_powerPointLayoutDragActive) return;
    _powerPointLayoutDragActive = true;
    _recordPowerPointLayoutChange();
  }

  void _finishPowerPointLayoutDrag() {
    _powerPointLayoutDragActive = false;
    _scheduleDraftSave();
  }

  void _undoPowerPointLayout() {
    if (_powerPointLayoutUndo.isEmpty) return;
    final previous = _powerPointLayoutUndo.removeLast();
    final current = _powerPointLayoutSnapshot();
    setState(() {
      _powerPointLayoutRedo.add(current);
      _restorePowerPointLayout(previous);
      _selectedPowerPointElementKey = null;
    });
    _scheduleDraftSave();
  }

  void _redoPowerPointLayout() {
    if (_powerPointLayoutRedo.isEmpty) return;
    final next = _powerPointLayoutRedo.removeLast();
    final current = _powerPointLayoutSnapshot();
    setState(() {
      _powerPointLayoutUndo.add(current);
      _restorePowerPointLayout(next);
      _selectedPowerPointElementKey = null;
    });
    _scheduleDraftSave();
  }

  void _setPowerPointCanvasZoom(double value) {
    setState(() => _powerPointCanvasZoom = value.clamp(.7, 1.35).toDouble());
  }

  void _changeMetricCardLayout(
    Map<String, dynamic> card,
    void Function(Map<String, double> layout) change,
  ) {
    final key = card['key']?.toString();
    if (key == null || key.isEmpty) return;
    _recordPowerPointLayoutChange();
    final next = _metricCardLayout(card);
    change(next);
    final width = (next['w'] ?? .1).clamp(.04, .96).toDouble();
    final height = (next['h'] ?? .1).clamp(.04, .96).toDouble();
    next
      ..['w'] = width
      ..['h'] = height
      ..['x'] = (next['x'] ?? 0).clamp(0.0, 1.0 - width).toDouble()
      ..['y'] = (next['y'] ?? 0).clamp(0.0, 1.0 - height).toDouble();
    setState(() {
      _powerPointLayout[key] = next;
      _selectedPowerPointElementKey = key;
    });
    _scheduleDraftSave();
  }

  void _nudgeMetricCard(Map<String, dynamic> card, double x, double y) {
    _changeMetricCardLayout(card, (layout) {
      layout['x'] = (layout['x'] ?? 0) + x;
      layout['y'] = (layout['y'] ?? 0) + y;
    });
  }

  void _alignMetricCard(Map<String, dynamic> card, String alignment) {
    _changeMetricCardLayout(card, (layout) {
      final width = layout['w'] ?? .1;
      final height = layout['h'] ?? .1;
      switch (alignment) {
        case 'left':
          layout['x'] = 0;
          break;
        case 'center':
          layout['x'] = (1 - width) / 2;
          break;
        case 'right':
          layout['x'] = 1 - width;
          break;
        case 'top':
          layout['y'] = 0;
          break;
        case 'middle':
          layout['y'] = (1 - height) / 2;
          break;
        case 'bottom':
          layout['y'] = 1 - height;
          break;
      }
    });
  }

  void _resetMetricCard(Map<String, dynamic> card) {
    final key = card['key']?.toString();
    if (key == null || key.isEmpty) return;
    _recordPowerPointLayoutChange();
    setState(() {
      _powerPointLayout.remove(key);
      _selectedPowerPointElementKey = null;
    });
    _scheduleDraftSave();
  }

  void _removeMetricCard(Map<String, dynamic> card) {
    final key = card['key']?.toString();
    if (key == null || key.isEmpty) return;
    _recordPowerPointLayoutChange();
    setState(() {
      _powerPointLayout[key] = <String, double>{'hidden': 1};
      _selectedPowerPointElementKey = null;
    });
    _scheduleDraftSave();
  }

  Future<void> _showPowerPointElementActions(
    Map<String, dynamic> element,
  ) async {
    final key = element['key']?.toString();
    if (key == null || key.split(':').length > 2) return;
    final canTransform = key.split(':').length == 2;
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('Edit content'),
              onTap: () => Navigator.pop(sheetContext, 'edit'),
            ),
            if (canTransform) ...[
              ListTile(
                leading: const Icon(Icons.open_with_rounded),
                title: const Text('Move card'),
                subtitle: const Text('Select it, then drag it anywhere on this slide.'),
                onTap: () => Navigator.pop(sheetContext, 'move'),
              ),
              ListTile(
                leading: const Icon(Icons.zoom_out_map_rounded),
                title: const Text('Make card smaller'),
                onTap: () => Navigator.pop(sheetContext, 'smaller'),
              ),
              ListTile(
                leading: const Icon(Icons.zoom_in_map_rounded),
                title: const Text('Make card larger'),
                onTap: () => Navigator.pop(sheetContext, 'larger'),
              ),
            ],
            ListTile(
              leading: const Icon(Icons.restart_alt_rounded),
              title: const Text('Reset card position and size'),
              onTap: () => Navigator.pop(sheetContext, 'reset'),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline, color: Colors.red),
              title: const Text('Remove this card from this report'),
              textColor: Colors.red,
              onTap: () => Navigator.pop(sheetContext, 'hide'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    if (action == 'edit') {
      await _editPowerPointElement(element);
      return;
    }
    if (action != 'move') _recordPowerPointLayoutChange();
    setState(() {
      if (action == 'move') {
        _selectedPowerPointElementKey = key;
      } else if (action == 'smaller' || action == 'larger') {
        final originalWidth = (element['w'] as num).toDouble();
        final originalHeight = (element['h'] as num).toDouble();
        final current = <String, double>{
          'x': (element['x'] as num).toDouble(),
          'y': (element['y'] as num).toDouble(),
          'w': originalWidth,
          'h': originalHeight,
          ...?_powerPointLayout[key],
        };
        final scale = action == 'smaller' ? .82 : 1.18;
        final width = ((current['w'] ?? originalWidth) * scale)
            .clamp(.04, 1.0)
            .toDouble();
        final height = ((current['h'] ?? originalHeight) * scale)
            .clamp(.04, 1.0)
            .toDouble();
        _powerPointLayout[key] = <String, double>{
          ...current,
          'x': (current['x'] ?? 0).clamp(0.0, 1.0 - width).toDouble(),
          'y': (current['y'] ?? 0).clamp(0.0, 1.0 - height).toDouble(),
          'w': width,
          'h': height,
        };
        _selectedPowerPointElementKey = key;
      } else if (action == 'reset') {
        _powerPointLayout.remove(key);
        _selectedPowerPointElementKey = null;
      } else if (action == 'hide') {
        _powerPointLayout[key] = <String, double>{'hidden': 1};
        _selectedPowerPointElementKey = null;
      }
    });
    _scheduleDraftSave();
    if (action == 'move' && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Card selected. Drag it to the required place.')),
      );
    }
  }

  Map<String, double> _metricCardLayout(Map<String, dynamic> card) {
    final key = card['key']?.toString() ?? '';
    return <String, double>{
      'x': (card['x'] as num).toDouble(),
      'y': (card['y'] as num).toDouble(),
      'w': (card['w'] as num).toDouble(),
      'h': (card['h'] as num).toDouble(),
      ...?_powerPointLayout[key],
    };
  }

  // Crop the rendered slide to the original card rectangle. The cropped
  // image contains the card background, icon and all text, so dragging a
  // card never leaves its value or decorative layers behind.
  Widget _metricCardCrop(
    Uint8List slideImage,
    Map<String, dynamic> card,
  ) {
    final x = (card['x'] as num).toDouble();
    final y = (card['y'] as num).toDouble();
    final width = (card['w'] as num).toDouble();
    final height = (card['h'] as num).toDouble();
    final horizontal = width >= .999
        ? 0.0
        : ((x / (1 - width)) * 2 - 1).clamp(-1.0, 1.0).toDouble();
    final vertical = height >= .999
        ? 0.0
        : ((y / (1 - height)) * 2 - 1).clamp(-1.0, 1.0).toDouble();
    return SizedBox.expand(
      child: FittedBox(
        fit: BoxFit.fill,
        child: ClipRect(
          child: Align(
            alignment: Alignment(horizontal, vertical),
            widthFactor: width,
            heightFactor: height,
            child: Image.memory(slideImage, fit: BoxFit.fill),
          ),
        ),
      ),
    );
  }

  Future<void> _showMetricCardActions(
    Map<String, dynamic> card,
    List<Map<String, dynamic>> elements,
  ) async {
    final key = card['key']?.toString();
    if (key == null || key.isEmpty) return;
    final matching = elements.where((element) => element['key'] == key);
    final representative = matching.isNotEmpty
        ? matching.first
        : <String, dynamic>{
            'key': key,
            'value': card['title']?.toString() ?? 'Metric card',
            'x': card['x'],
            'y': card['y'],
            'w': card['w'],
            'h': card['h'],
          };
    await _showPowerPointElementActions(representative);
  }

  Widget _editablePowerPointSlide(Map<String, dynamic> slide) {
    final bytes = slide['image'] as Uint8List;
    final png = ByteData.sublistView(bytes);
    final aspect = png.getUint32(16) / png.getUint32(20);
    final elements = (slide['elements'] as List).cast<Map<String, dynamic>>();
    final metricCards = (slide['metricCards'] as List? ?? const [])
        .whereType<Map>()
        .map(Map<String, dynamic>.from)
        .toList();
    bool isInsideMetricCard(Map<String, dynamic> element) {
      final x = (element['x'] as num).toDouble();
      final y = (element['y'] as num).toDouble();
      return metricCards.any((card) {
        final cardX = (card['x'] as num).toDouble();
        final cardY = (card['y'] as num).toDouble();
        final cardWidth = (card['w'] as num).toDouble();
        final cardHeight = (card['h'] as num).toDouble();
        return x >= cardX - .002 && x < cardX + cardWidth + .002 &&
            y >= cardY - .002 && y < cardY + cardHeight + .002;
      });
    }
    return AspectRatio(
      aspectRatio: aspect,
      child: LayoutBuilder(
        builder: (context, size) => Stack(
          fit: StackFit.expand,
          children: [
            Image.memory(bytes, semanticLabel: slide['title']?.toString()),
            // Cover the original position only after a card was moved or
            // removed. A cropped card image is then rendered at its new
            // position, keeping every visual layer together in real time.
            for (final card in metricCards)
              if (_powerPointLayout.containsKey(card['key']?.toString()))
                Positioned(
                  left: (card['x'] as num).toDouble() * size.maxWidth,
                  top: (card['y'] as num).toDouble() * size.maxHeight,
                  width: (card['w'] as num).toDouble() * size.maxWidth,
                  height: (card['h'] as num).toDouble() * size.maxHeight,
                  child: const ColoredBox(color: Colors.white),
                ),
            for (final card in metricCards)
              if ((_powerPointLayout[card['key']?.toString()]?['hidden'] ??
                      0) !=
                  1 &&
                  _powerPointLayout.containsKey(card['key']?.toString()))
                Positioned(
                  left: (_metricCardLayout(card)['x'] ?? 0) * size.maxWidth,
                  top: (_metricCardLayout(card)['y'] ?? 0) * size.maxHeight,
                  width: (_metricCardLayout(card)['w'] ?? 0) * size.maxWidth,
                  height:
                      (_metricCardLayout(card)['h'] ?? 0) * size.maxHeight,
                  child: _metricCardCrop(bytes, card),
                ),
            // Metric-card gestures are deliberately separate from text-box
            // gestures. This makes a card one object for edit/move/delete.
            for (final card in metricCards)
              if ((_powerPointLayout[card['key']?.toString()]?['hidden'] ??
                      0) !=
                  1)
                Positioned(
                  left: (_metricCardLayout(card)['x'] ?? 0) * size.maxWidth,
                  top: (_metricCardLayout(card)['y'] ?? 0) * size.maxHeight,
                  width: (_metricCardLayout(card)['w'] ?? 0) * size.maxWidth,
                  height:
                      (_metricCardLayout(card)['h'] ?? 0) * size.maxHeight,
                  child: GestureDetector(
                    onTap: () => setState(
                      () => _selectedPowerPointElementKey =
                          card['key']?.toString(),
                    ),
                    onLongPress: () =>
                        _showMetricCardActions(card, elements),
                    onPanStart: (_) => _beginPowerPointLayoutDrag(),
                    onPanUpdate: (details) {
                      final key = card['key']!.toString();
                      final current = _metricCardLayout(card);
                      final width = current['w'] ?? 0;
                      final height = current['h'] ?? 0;
                      // Snap to a compact slide grid, keeping rows and
                      // columns tidy while still allowing free placement.
                      double snap(double value) =>
                          ((value * 48).round().clamp(0, 48) / 48).toDouble();
                      setState(() {
                        _selectedPowerPointElementKey = key;
                        _powerPointLayout[key] = <String, double>{
                          ...current,
                          'x': snap(((current['x'] ?? 0) +
                                  (details.delta.dx / size.maxWidth))
                              .clamp(0.0, 1.0 - width)
                              .toDouble()),
                          'y': snap(((current['y'] ?? 0) +
                                  (details.delta.dy / size.maxHeight))
                              .clamp(0.0, 1.0 - height)
                              .toDouble()),
                        };
                      });
                    },
                    onPanEnd: (_) => _finishPowerPointLayoutDrag(),
                    onPanCancel: _finishPowerPointLayoutDrag,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        border: _selectedPowerPointElementKey ==
                                    card['key']?.toString() ||
                                _powerPointLayout.containsKey(
                                  card['key']?.toString(),
                                )
                            ? Border.all(
                                color: const Color(0xff0866e8), width: 1.5)
                            : null,
                      ),
                    ),
                  ),
                ),
            for (final element in elements)
              if (!isInsideMetricCard(element))
              if ((_powerPointLayout[element['key']?.toString()]?['hidden'] ??
                      0) !=
                  1)
              Positioned(
                left:
                    (_powerPointLayout[element['key']?.toString()]?['x'] ??
                        (element['x'] as num).toDouble()) *
                    size.maxWidth,
                top:
                    (_powerPointLayout[element['key']?.toString()]?['y'] ??
                        (element['y'] as num).toDouble()) *
                    size.maxHeight,
                width:
                    (_powerPointLayout[element['key']?.toString()]?['w'] ??
                        (element['w'] as num).toDouble()) *
                    size.maxWidth,
                height:
                    (_powerPointLayout[element['key']?.toString()]?['h'] ??
                        (element['h'] as num).toDouble()) *
                    size.maxHeight,
                child: GestureDetector(
                  onLongPress: () => _showPowerPointElementActions(element),
                  onPanStart: metricCards.isNotEmpty ||
                          element['key']?.toString().split(':').length != 2
                      ? null
                      : (_) => _beginPowerPointLayoutDrag(),
                  onPanUpdate: metricCards.isNotEmpty ||
                          element['key']?.toString().split(':').length !=
                              2
                      ? null
                      : (details) {
                          final key = element['key'].toString();
                          final originalWidth =
                              (element['w'] as num).toDouble();
                          final originalHeight =
                              (element['h'] as num).toDouble();
                          final current = <String, double>{
                            'x': (element['x'] as num).toDouble(),
                            'y': (element['y'] as num).toDouble(),
                            'w': originalWidth,
                            'h': originalHeight,
                            ...?_powerPointLayout[key],
                          };
                          final width = current['w'] ?? originalWidth;
                          final height = current['h'] ?? originalHeight;
                          setState(() {
                            _powerPointLayout[key] = <String, double>{
                              ...current,
                              'x': ((current['x'] ?? 0) +
                                      (details.delta.dx / size.maxWidth))
                                  .clamp(0.0, 1.0 - width)
                                  .toDouble(),
                              'y': ((current['y'] ?? 0) +
                                      (details.delta.dy / size.maxHeight))
                                  .clamp(0.0, 1.0 - height)
                                  .toDouble(),
                            };
                          });
                        },
                  onPanEnd: metricCards.isNotEmpty ||
                          element['key']?.toString().split(':').length != 2
                      ? null
                      : (_) => _finishPowerPointLayoutDrag(),
                  onPanCancel: metricCards.isNotEmpty ||
                          element['key']?.toString().split(':').length != 2
                      ? null
                      : _finishPowerPointLayoutDrag,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      border: _selectedPowerPointElementKey ==
                                  element['key']?.toString() ||
                              _powerPointLayout.containsKey(
                                element['key']?.toString(),
                              )
                          ? Border.all(
                              color: const Color(0xff0866e8),
                              width: 1.5,
                            )
                          : null,
                    ),
                    child: Material(
                      type: MaterialType.transparency,
                      child: InkWell(
                    onTap: () => _editPowerPointElement(element),
                    hoverColor: const Color(0x330866E8),
                    child: Semantics(
                      label: element['target'] != null
                          ? 'Replace report image'
                          : 'Edit ' +
                                (element['value']?.toString().isNotEmpty == true
                                    ? element['value'] as String
                                    : 'empty cell'),
                      child:
                          element['target'] == null &&
                              _powerPointEdits[element['key']] != null &&
                              _powerPointEdits[element['key']] !=
                                  element['value']
                          ? Builder(
                              builder: (context) {
                                final style = Map<String, dynamic>.from(
                                  (element['style'] as Map?) ??
                                      const <String, dynamic>{},
                                );
                                final sourceHeight =
                                    (element['sourceHeight'] as num?)
                                        ?.toDouble() ??
                                    0;
                                final isTableCell =
                                    (element['key']
                                            ?.toString()
                                            .split(':')
                                            .length ??
                                        0) >=
                                    4;
                                final pptFontSize =
                                    (style['fontSize'] as num?)?.toDouble() ??
                                    (isTableCell ? 1600 : 0);
                                final boxHeight =
                                    (element['h'] as num).toDouble() *
                                    size.maxHeight;
                                final fontSize =
                                    sourceHeight > 0 && pptFontSize > 0
                                    ? (boxHeight *
                                              pptFontSize *
                                              12700 /
                                              100 /
                                              sourceHeight)
                                          .clamp(8.0, 80.0)
                                          .toDouble()
                                    : 13.0;
                                final colorValue =
                                    style['fontColor'] as String?;
                                final backgroundValue =
                                    style['backgroundColor'] as String?;
                                final textAlign = switch (style['textAlign']) {
                                  'ctr' => TextAlign.center,
                                  'r' => TextAlign.right,
                                  'just' => TextAlign.justify,
                                  _ => TextAlign.left,
                                };
                                final verticalAlign =
                                    switch (style['verticalAlign']) {
                                      'ctr' => Alignment.center,
                                      'b' => Alignment.bottomLeft,
                                      _ => Alignment.centerLeft,
                                    };
                                Color? xmlColor(String? value) => value == null
                                    ? null
                                    : Color(int.parse('FF$value', radix: 16));
                                return Container(
                                  color:
                                      xmlColor(backgroundValue) ??
                                      Colors.transparent,
                                  alignment: verticalAlign,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 3,
                                  ),
                                  child: Text(
                                    _powerPointEdits[element['key']]!,
                                    maxLines: 5,
                                    softWrap: true,
                                    overflow: TextOverflow.ellipsis,
                                    textAlign: textAlign,
                                    style: TextStyle(
                                      color:
                                          xmlColor(colorValue) ??
                                          const Color(0xFF142F61),
                                      fontFamily:
                                          style['fontFamily'] as String?,
                                      fontSize: fontSize,
                                      fontWeight: style['bold'] == true
                                          ? FontWeight.bold
                                          : FontWeight.normal,
                                      fontStyle: style['italic'] == true
                                          ? FontStyle.italic
                                          : FontStyle.normal,
                    ),
                  ),
                                  );
                              },
                            )
                          : null,
                    ),
                  ),
                ),
              ),
              ),
              ),
          ],
        ),
      ),
    );
  }

  int get _reportImageCount =>
      uploads.values.fold<int>(0, (total, images) => total + images.length) +
      creativeShowcaseUploads.length +
      _templateScreenshotValues.length;

  int get _reportValueCount => metrics.values.fold<int>(
    0,
    (total, values) =>
        total + values.values.where((value) => value.trim().isNotEmpty).length,
  );

  List<_ReportQualityItem> get _reportQuality {
    final result = <_ReportQualityItem>[];
    final unassigned = uploads[_needsProvider]?.length ?? 0;
    if (unassigned > 0) {
      result.add(
        _ReportQualityItem(
          severity: _ReportQualitySeverity.blocking,
          message:
              '$unassigned screenshot${unassigned == 1 ? '' : 's'} still need a provider assignment.',
        ),
      );
    }
    if (_reportImageCount == 0 &&
        _reportValueCount == 0 &&
        _powerPointEdits.isEmpty) {
      result.add(
        const _ReportQualityItem(
          severity: _ReportQualitySeverity.blocking,
          message:
              'Add a dashboard, report image, or report value before submitting.',
        ),
      );
    }
    final unreadDashboards = _dashboardProviders.where((provider) {
      final hasImage = uploads[provider]?.isNotEmpty ?? false;
      final hasValue =
          metrics[provider]?.values.any(
            (value) => value.trim().isNotEmpty && value.trim() != _notProvided,
          ) ??
          false;
      return hasImage && !hasValue;
    }).length;
    if (unreadDashboards > 0) {
      result.add(
        _ReportQualityItem(
          severity: _ReportQualitySeverity.warning,
          message:
              '$unreadDashboards uploaded dashboard${unreadDashboards == 1 ? '' : 's'} still have no confirmed values.',
        ),
      );
    }
    final missingValues = metrics.values.fold<int>(
      0,
      (total, values) =>
          total +
          values.values.where((value) => value.trim() == _notProvided).length,
    );
    if (missingValues > 0) {
      result.add(
        _ReportQualityItem(
          severity: _ReportQualitySeverity.warning,
          message:
              '$missingValues value${missingValues == 1 ? '' : 's'} are marked —. Check them before the client receives the report.',
        ),
      );
    }
    if (_slideComments.isNotEmpty) {
      result.add(
        _ReportQualityItem(
          severity: _ReportQualitySeverity.ready,
          message:
              '${_slideComments.length} slide note${_slideComments.length == 1 ? '' : 's'} will be available to the approver.',
        ),
      );
    }
    if (result.isEmpty) {
      result.add(
        const _ReportQualityItem(
          severity: _ReportQualitySeverity.ready,
          message: 'All required report checks are clear.',
        ),
      );
    }
    return result;
  }

  bool get _hasBlockingQualityIssue => _reportQuality.any(
    (item) => item.severity == _ReportQualitySeverity.blocking,
  );

  String _slideId(Map<String, dynamic> slide, int index) =>
      slide['sourceSlideId']?.toString().trim().isNotEmpty == true
      ? slide['sourceSlideId'].toString()
      : 'slide-$index';

  String _slideTitle(Map<String, dynamic> slide, int index) {
    final title = slide['title']?.toString().trim() ?? '';
    return title.isEmpty ? 'Slide ${index + 1}' : 'Slide ${index + 1} · $title';
  }

  Future<bool> _showQualityCheck({bool forSubmission = false}) async {
    final items = _reportQuality;
    final blocked = items.any(
      (item) => item.severity == _ReportQualitySeverity.blocking,
    );
    final proceed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Row(
          children: [
            Icon(
              blocked ? Icons.error_outline_rounded : Icons.verified_outlined,
              color: blocked ? Colors.red.shade700 : const Color(0xff16a34a),
            ),
            const SizedBox(width: 10),
            Text(
              forSubmission
                  ? 'Submission quality check'
                  : 'Report quality check',
            ),
          ],
        ),
        content: SizedBox(
          width: 540,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                blocked
                    ? 'Resolve the blocking items before sending this report for approval.'
                    : 'Review the notes below before the client-facing approval step.',
              ),
              const SizedBox(height: 14),
              ...items.map((item) {
                final color = switch (item.severity) {
                  _ReportQualitySeverity.blocking => Colors.red.shade700,
                  _ReportQualitySeverity.warning => const Color(0xffb7791f),
                  _ReportQualitySeverity.ready => const Color(0xff168657),
                };
                final icon = switch (item.severity) {
                  _ReportQualitySeverity.blocking => Icons.cancel_outlined,
                  _ReportQualitySeverity.warning => Icons.warning_amber_rounded,
                  _ReportQualitySeverity.ready =>
                    Icons.check_circle_outline_rounded,
                };
                return Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(icon, size: 19, color: color),
                      const SizedBox(width: 9),
                      Expanded(child: Text(item.message)),
                    ],
                  ),
                );
              }),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(forSubmission ? 'Review report' : 'Close'),
          ),
          if (forSubmission && !blocked)
            FilledButton.icon(
              onPressed: () => Navigator.pop(dialogContext, true),
              icon: const Icon(Icons.send_rounded),
              label: const Text('Submit for approval'),
            ),
        ],
      ),
    );
    return proceed == true;
  }

  Widget _workspaceStatusBar() {
    final status = _savingPowerPoint
        ? 'Saving changes…'
        : _draftSaveScheduled
        ? 'Changes waiting to save'
        : _draftSaveError != null
        ? 'Save needs attention'
        : _lastDraftSavedAt != null
        ? 'Saved ${TimeOfDay.fromDateTime(_lastDraftSavedAt!).format(context)}'
        : 'Draft ready';
    final statusColor = _draftSaveError != null
        ? Colors.red.shade700
        : _savingPowerPoint || _draftSaveScheduled
        ? const Color(0xffa16207)
        : const Color(0xff168657);
    final completed = <bool>[
      _reportImageCount > 0,
      !_hasUnassignedScreenshots,
      _uploadsRead || !_hasAssignedDashboardUploads,
      _templatePreviewSlides.isNotEmpty || _powerPointEdits.isNotEmpty,
      !_hasBlockingQualityIssue,
    ].where((done) => done).length;
    Widget chip(IconData icon, String label, Color color) => Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: color.withValues(alpha: .10),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(width: 6),
          Text(
            label,
            style: TextStyle(
              color: color,
              fontWeight: FontWeight.w700,
              fontSize: 12,
            ),
          ),
        ],
      ),
    );
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xffdce8fb)),
      ),
      child: Wrap(
        spacing: 10,
        runSpacing: 10,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          chip(
            Icons.folder_open_outlined,
            'Draft #${_reportDraftId ?? 'new'} · $_defaultReportMonthLabel',
            ReportBrand.navy,
          ),
          chip(
            _draftSaveError != null
                ? Icons.cloud_off_outlined
                : _savingPowerPoint || _draftSaveScheduled
                ? Icons.cloud_sync_outlined
                : Icons.cloud_done_outlined,
            status,
            statusColor,
          ),
          chip(
            Icons.fact_check_outlined,
            '$completed / 5 checks complete',
            ReportBrand.blue,
          ),
          if ((_restoredDraftSummary ?? '').isNotEmpty)
            Text(
              _restoredDraftSummary!,
              style: const TextStyle(
                color: ReportBrand.mutedOnLight,
                fontSize: 12,
              ),
            ),
          if (_draftSaveError != null)
            TextButton.icon(
              onPressed: _savingPowerPoint ? null : _savePowerPoint,
              icon: const Icon(Icons.refresh_rounded, size: 17),
              label: const Text('Retry save'),
            ),
        ],
      ),
    );
  }

  Widget _powerPointWorkflowActions() => Wrap(
    alignment: WrapAlignment.end,
    spacing: 10,
    runSpacing: 8,
    children: [
      OutlinedButton(
        onPressed: () {
          setState(() => review = false);
          _scheduleDraftSave();
        },
        child: const Text('Back to dashboards'),
      ),
      OutlinedButton.icon(
        onPressed: () {
          setState(() => _templateView = false);
          _scheduleDraftSave();
        },
        icon: const Icon(Icons.list_alt_rounded),
        label: const Text('Form view'),
      ),
      FilledButton.icon(
        onPressed: _passingReport ? null : passReport,
        style: FilledButton.styleFrom(backgroundColor: const Color(0xff16a34a)),
        icon: _passingReport
            ? const SizedBox.square(
                dimension: 16,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: Colors.white,
                ),
              )
            : const Icon(Icons.send_rounded),
        label: Text(
          _passingReport ? 'Submitting…' : 'Pass report for approval',
        ),
      ),
      OutlinedButton.icon(
        onPressed: _reportLocked || _reportDraftId == null || _savingPowerPoint
            ? null
            : _downloadEditablePowerPoint,
        icon: const Icon(Icons.download_outlined),
        label: const Text('Edit in PowerPoint'),
      ),
    ],
  );

  Widget _templatePreview() => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        'Review Full Report — ${widget.business['name'] ?? 'Client'} · $_defaultReportMonthLabel',
        style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w800),
      ),
      const SizedBox(height: 6),
      const Text(
        'Tap text or a table cell to edit it. Applied values stay in the report when slides refresh; tap an uploaded image to replace it. Deleting a page removes only that page from this report draft.',
        style: TextStyle(color: Color(0xff5c6f93)),
      ),
      const SizedBox(height: 4),
      const Text(
        'Card controls: long-press a card to move it, change its size, reset it, or remove it. Drag a selected card to place it anywhere on the slide.',
        style: TextStyle(color: Color(0xff5c6f93), fontSize: 12),
      ),
      const SizedBox(height: 16),
      _workspaceStatusBar(),
      const SizedBox(height: 12),
      Wrap(
        spacing: 10,
        runSpacing: 8,
        children: [
          if (_templateFields.isNotEmpty)
            TextButton(
              onPressed: _editTemplateFields,
              child: const Text('Template fields'),
            ),
          FilledButton.icon(
            onPressed:
                _savingPowerPoint ||
                    (_reportDraftId == null && _editingSubmissionId == null)
                ? null
                : _savePowerPoint,
            icon: const Icon(Icons.save_outlined),
            label: Text(_savingPowerPoint ? 'Saving…' : 'Save report'),
          ),
          OutlinedButton.icon(
            onPressed: _refreshTemplatePreview,
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('Refresh slides'),
          ),
          OutlinedButton.icon(
            onPressed: _choosePowerPointPlatforms,
            icon: const Icon(Icons.tune_outlined),
            label: const Text('Platforms'),
          ),
          OutlinedButton.icon(
            onPressed: _powerPointImages,
            icon: const Icon(Icons.add_photo_alternate_outlined),
            label: const Text('Report images'),
          ),
          OutlinedButton.icon(
            onPressed: _showQualityCheck,
            icon: Icon(
              _hasBlockingQualityIssue
                  ? Icons.error_outline_rounded
                  : Icons.verified_outlined,
            ),
            label: const Text('Quality check'),
          ),
          if (_deletedPowerPointSlideIds.isNotEmpty)
            PopupMenuButton<String>(
              tooltip: 'Restore deleted page',
              onSelected: _restorePowerPointSlide,
              itemBuilder: (_) => _deletedPowerPointSlideIds
                  .map(
                    (id) => PopupMenuItem<String>(
                      value: id,
                      child: Text(
                        'Restore ${_deletedPowerPointSlideTitles[id] ?? 'page $id'}',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  )
                  .toList(),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
                decoration: BoxDecoration(
                  border: Border.all(color: const Color(0xff8ea8cf)),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.settings_backup_restore_outlined,
                      size: 18,
                    ),
                    const SizedBox(width: 7),
                    Text('Restore (${_deletedPowerPointSlideIds.length})'),
                  ],
                ),
              ),
            ),
        ],
      ),
      const SizedBox(height: 12),
      SizedBox(
        height: 760,
        child: FutureBuilder<List<Map<String, dynamic>>>(
          future: _templatePreviewFuture,
          builder: (context, snapshot) {
            if (snapshot.connectionState == ConnectionState.waiting &&
                !snapshot.hasData) {
              return const Center(child: CircularProgressIndicator());
            }
            if (snapshot.hasError) {
              return Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'Unable to render the PowerPoint template: '
                      '${snapshot.error}',
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      onPressed: _refreshTemplatePreview,
                      icon: const Icon(Icons.refresh_rounded),
                      label: const Text('Retry'),
                    ),
                  ],
                ),
              );
            }
            final slides = snapshot.data;
            if (slides == null || slides.isEmpty) {
              return Center(
                child: OutlinedButton.icon(
                  onPressed: _refreshTemplatePreview,
                  icon: const Icon(Icons.visibility_outlined),
                  label: const Text('Load PowerPoint template preview'),
                ),
              );
            }
            return _powerPointWorkspace(slides);
          },
        ),
      ),
      const SizedBox(height: 12),
      _powerPointWorkflowActions(),
    ],
  );

  Widget _powerPointWorkspace(List<Map<String, dynamic>> slides) {
    final selectedIndex = _selectedPowerPointSlideIndex
        .clamp(0, slides.length - 1)
        .toInt();
    final selected = slides[selectedIndex];
    final selectedId = _slideId(selected, selectedIndex);
    final metricCards = (selected['metricCards'] as List? ?? const [])
        .whereType<Map>()
        .map(Map<String, dynamic>.from)
        .toList();
    Map<String, dynamic>? selectedMetricCard;
    for (final card in metricCards) {
      if (card['key']?.toString() == _selectedPowerPointElementKey) {
        selectedMetricCard = card;
        break;
      }
    }

    Widget slideThumbnail(int index, {bool compact = false}) {
      final slide = slides[index];
      final bytes = slide['image'] as Uint8List;
      final isSelected = index == selectedIndex;
      return InkWell(
        onTap: () => setState(() => _selectedPowerPointSlideIndex = index),
        borderRadius: BorderRadius.circular(11),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: isSelected ? const Color(0xffedf5ff) : Colors.white,
            borderRadius: BorderRadius.circular(11),
            border: Border.all(
              color: isSelected ? ReportBrand.blue : const Color(0xffdce8fb),
              width: isSelected ? 2 : 1,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: Image.memory(
                    bytes,
                    fit: BoxFit.cover,
                    filterQuality: FilterQuality.low,
                    cacheWidth: compact ? 220 : 300,
                  ),
                ),
              ),
              const SizedBox(height: 5),
              Text(
                _slideTitle(slide, index),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: isSelected ? FontWeight.w800 : FontWeight.w600,
                  color: ReportBrand.navy,
                ),
              ),
            ],
          ),
        ),
      );
    }

    Widget slideRail({required bool vertical}) => Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: const Color(0xfff8fbff),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: Color(0xffdce8fb)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(9),
        child: vertical
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'SLIDES',
                    style: TextStyle(
                      fontWeight: FontWeight.w900,
                      fontSize: 11,
                      letterSpacing: 1,
                    ),
                  ),
                  const SizedBox(height: 9),
                  Expanded(
                    child: ListView.separated(
                      itemCount: slides.length,
                      cacheExtent: 360,
                      separatorBuilder: (_, _) => const SizedBox(height: 8),
                      itemBuilder: (_, index) => SizedBox(
                        height: 118,
                        child: slideThumbnail(index, compact: true),
                      ),
                    ),
                  ),
                ],
              )
            : ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: slides.length,
                cacheExtent: 440,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (_, index) => SizedBox(
                  width: 170,
                  child: slideThumbnail(index, compact: true),
                ),
              ),
      ),
    );

    Widget studioToolbar() => Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      color: const Color(0xfff8fbff),
      child: Wrap(
        spacing: 4,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 6),
            child: Text(
              'PPT STUDIO',
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w900,
                letterSpacing: 1,
                color: ReportBrand.mutedOnLight,
              ),
            ),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: 'Undo last card change',
            onPressed: _powerPointLayoutUndo.isEmpty
                ? null
                : _undoPowerPointLayout,
            icon: const Icon(Icons.undo_rounded),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: 'Redo card change',
            onPressed: _powerPointLayoutRedo.isEmpty
                ? null
                : _redoPowerPointLayout,
            icon: const Icon(Icons.redo_rounded),
          ),
          const SizedBox(width: 6),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: 'Zoom out',
            onPressed: _powerPointCanvasZoom <= .7
                ? null
                : () => _setPowerPointCanvasZoom(_powerPointCanvasZoom - .1),
            icon: const Icon(Icons.zoom_out_rounded),
          ),
          Text(
            '${(_powerPointCanvasZoom * 100).round()}%',
            style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 12),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: 'Zoom in',
            onPressed: _powerPointCanvasZoom >= 1.35
                ? null
                : () => _setPowerPointCanvasZoom(_powerPointCanvasZoom + .1),
            icon: const Icon(Icons.zoom_in_rounded),
          ),
          TextButton(
            onPressed: _powerPointCanvasZoom == 1.0
                ? null
                : () => _setPowerPointCanvasZoom(1.0),
            child: const Text('100%'),
          ),
          if (selectedMetricCard != null) ...[
            const SizedBox(width: 6),
            PopupMenuButton<String>(
              tooltip: 'Align selected card',
              onSelected: (value) =>
                  _alignMetricCard(selectedMetricCard!, value),
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'left', child: Text('Align left')),
                PopupMenuItem(value: 'center', child: Text('Center')),
                PopupMenuItem(value: 'right', child: Text('Align right')),
                PopupMenuDivider(),
                PopupMenuItem(value: 'top', child: Text('Align top')),
                PopupMenuItem(value: 'middle', child: Text('Middle')),
                PopupMenuItem(value: 'bottom', child: Text('Align bottom')),
              ],
              child: const Padding(
                padding: EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.format_align_center_rounded, size: 18),
                    SizedBox(width: 4),
                    Text('Align'),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );

    Widget canvas() => Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: const BorderSide(color: Color(0xffdce8fb)),
      ),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    _slideTitle(selected, selectedIndex),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontWeight: FontWeight.w800,
                      color: ReportBrand.navy,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Previous slide',
                  onPressed: selectedIndex == 0
                      ? null
                      : () => setState(
                          () =>
                              _selectedPowerPointSlideIndex = selectedIndex - 1,
                        ),
                  icon: const Icon(Icons.chevron_left_rounded),
                ),
                IconButton(
                  tooltip: 'Next slide',
                  onPressed: selectedIndex >= slides.length - 1
                      ? null
                      : () => setState(
                          () =>
                              _selectedPowerPointSlideIndex = selectedIndex + 1,
                        ),
                  icon: const Icon(Icons.chevron_right_rounded),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          studioToolbar(),
          const Divider(height: 1),
          Expanded(
            child: Container(
              color: const Color(0xffedf2f9),
              alignment: Alignment.center,
              padding: const EdgeInsets.all(16),
              child: LayoutBuilder(
                builder: (context, viewport) => SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: SizedBox(
                    width: viewport.maxWidth * _powerPointCanvasZoom,
                    child: SingleChildScrollView(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 1000),
                        child: _editablePowerPointSlide(selected),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Container(
            width: double.infinity,
            color: const Color(0xfff8fbff),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: const Text(
              'Click a card to select it; use the Inspector or long-press for card options. Click text or a table cell to edit it. The full image is decoded only for this selected slide.',
              style: TextStyle(fontSize: 11, color: ReportBrand.mutedOnLight),
            ),
          ),
        ],
      ),
    );

    Widget inspector() {
      final elements = (selected['elements'] as List? ?? const <dynamic>[]);
      final editCount = elements.where((raw) {
        if (raw is! Map) return false;
        return _powerPointEdits.containsKey(raw['key']?.toString());
      }).length;
      return Card(
        margin: EdgeInsets.zero,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: const BorderSide(color: Color(0xffdce8fb)),
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'SLIDE PROPERTIES',
                style: TextStyle(
                  fontWeight: FontWeight.w900,
                  fontSize: 11,
                  letterSpacing: 1,
                  color: ReportBrand.mutedOnLight,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                _slideTitle(selected, selectedIndex),
                style: const TextStyle(
                  fontWeight: FontWeight.w800,
                  color: ReportBrand.navy,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                '$editCount edited element${editCount == 1 ? '' : 's'}',
                style: const TextStyle(
                  fontSize: 12,
                  color: ReportBrand.mutedOnLight,
                ),
              ),
              if (selectedMetricCard != null) ...[
                const Divider(height: 28),
                const Text(
                  'SELECTED CARD',
                  style: TextStyle(
                    fontWeight: FontWeight.w900,
                    fontSize: 11,
                    letterSpacing: 1,
                    color: ReportBrand.mutedOnLight,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  selectedMetricCard['title']?.toString() ?? 'Metric card',
                  style: const TextStyle(
                    fontWeight: FontWeight.w800,
                    color: ReportBrand.navy,
                  ),
                ),
                const SizedBox(height: 6),
                const Text(
                  'Use arrows for precise movement. Align places the card on the slide edge or center.',
                  style: TextStyle(
                    fontSize: 11,
                    color: ReportBrand.mutedOnLight,
                  ),
                ),
                Wrap(
                  spacing: 2,
                  children: [
                    IconButton(
                      tooltip: 'Move left',
                      onPressed: () =>
                          _nudgeMetricCard(selectedMetricCard!, -.02, 0),
                      icon: const Icon(Icons.arrow_back_rounded),
                    ),
                    IconButton(
                      tooltip: 'Move up',
                      onPressed: () =>
                          _nudgeMetricCard(selectedMetricCard!, 0, -.02),
                      icon: const Icon(Icons.arrow_upward_rounded),
                    ),
                    IconButton(
                      tooltip: 'Move down',
                      onPressed: () =>
                          _nudgeMetricCard(selectedMetricCard!, 0, .02),
                      icon: const Icon(Icons.arrow_downward_rounded),
                    ),
                    IconButton(
                      tooltip: 'Move right',
                      onPressed: () =>
                          _nudgeMetricCard(selectedMetricCard!, .02, 0),
                      icon: const Icon(Icons.arrow_forward_rounded),
                    ),
                  ],
                ),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    OutlinedButton.icon(
                      onPressed: () => _showMetricCardActions(
                        selectedMetricCard!,
                        elements.whereType<Map>().map(
                          (element) => Map<String, dynamic>.from(element),
                        ).toList(),
                      ),
                      icon: const Icon(Icons.tune_rounded, size: 17),
                      label: const Text('Card options'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => _resetMetricCard(selectedMetricCard!),
                      icon: const Icon(Icons.restart_alt_rounded, size: 17),
                      label: const Text('Reset card'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => _removeMetricCard(selectedMetricCard!),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.red.shade700,
                      ),
                      icon: const Icon(Icons.delete_outline_rounded, size: 17),
                      label: const Text('Remove'),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 16),
              TextFormField(
                key: ValueKey('slide_comment_$selectedId'),
                initialValue: _slideComments[selectedId] ?? '',
                minLines: 3,
                maxLines: 5,
                onChanged: (value) {
                  final note = value.trim();
                  setState(() {
                    if (note.isEmpty) {
                      _slideComments.remove(selectedId);
                    } else {
                      _slideComments[selectedId] = note;
                    }
                  });
                  _scheduleDraftSave();
                },
                decoration: const InputDecoration(
                  labelText: 'Note for approver (optional)',
                  hintText: 'Example: Client requested this copy on slide 4.',
                  alignLabelWithHint: true,
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: () => _deletePowerPointSlide(selected),
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.red.shade700,
                ),
                icon: const Icon(Icons.delete_outline_rounded),
                label: const Text('Delete this slide'),
              ),
              const SizedBox(height: 8),
              const Text(
                'Deleting only changes this report draft; the shared template remains safe.',
                style: TextStyle(fontSize: 11, color: ReportBrand.mutedOnLight),
              ),
            ],
          ),
        ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 1050;
        if (wide) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(width: 220, child: slideRail(vertical: true)),
              const SizedBox(width: 12),
              Expanded(flex: 5, child: canvas()),
              const SizedBox(width: 12),
              SizedBox(width: 276, child: inspector()),
            ],
          );
        }
        return Column(
          children: [
            SizedBox(height: 122, child: slideRail(vertical: false)),
            const SizedBox(height: 12),
            Expanded(child: canvas()),
            const SizedBox(height: 12),
            SizedBox(height: 215, child: inspector()),
          ],
        );
      },
    );
  }

  Widget _templateFieldFormSection() {
    final textFields = _templateFields
        .where((field) => field['field_type'] == 'text')
        .toList();
    final imageFields = _templateFields
        .where((field) => field['field_type'] == 'image')
        .toList();
    if (textFields.isEmpty && imageFields.isEmpty) {
      return const SizedBox.shrink();
    }
    return Card(
      color: const Color(0xfff4f8ff),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text(
                    'Fields from the active PPTX',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
                  ),
                ),
                TextButton.icon(
                  onPressed: () => _saveTemplateFieldValues(
                    Map<String, String>.from(_templateFieldValues),
                  ),
                  icon: const Icon(Icons.save_outlined),
                  label: const Text('Save report'),
                ),
              ],
            ),
            const Text(
              'These values map directly to the {{field_key}} placeholders in '
              'the selected template.',
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 12,
              runSpacing: 10,
              children: textFields.map((field) {
                final key = _templateFieldKey(field['field_key']);
                return SizedBox(
                  width: 300,
                  child: TextFormField(
                    key: ValueKey('template_form_$key'),
                    initialValue: _templateFieldValues[key] ?? '',
                    maxLines: 2,
                    onChanged: (value) {
                      _updateReportFormValue(_templateFieldValues, key, value);
                    },
                    decoration: InputDecoration(
                      labelText: '${field['label'] ?? key}  ({{$key}})',
                      border: const OutlineInputBorder(),
                    ),
                  ),
                );
              }).toList(),
            ),
            if (imageFields.isNotEmpty) ...[
              const SizedBox(height: 14),
              const Text(
                'PPTX image placeholders',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: imageFields.map((field) {
                  final key = _templateFieldKey(field['field_key']);
                  final image = _templateScreenshotValues[key];
                  return Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      OutlinedButton.icon(
                        onPressed: () => _pickTemplateScreenshot(key),
                        icon: Icon(
                          image == null
                              ? Icons.add_photo_alternate_outlined
                              : Icons.image_outlined,
                        ),
                        label: Text(
                          image == null
                              ? '${field['label'] ?? key}: Add image'
                              : '${field['label'] ?? key}: Change image',
                        ),
                      ),
                      if (image != null)
                        IconButton(
                          tooltip: 'Remove image',
                          onPressed: () {
                            setState(
                              () => _templateScreenshotValues.remove(key),
                            );
                            _markDraftImagesRemoved();
                            _scheduleDraftSave();
                          },
                          icon: const Icon(Icons.delete_outline_rounded),
                        ),
                    ],
                  );
                }).toList(),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget preview(List<String> active) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        'Review Full Report — ${widget.business['name'] ?? 'Client'} · $_defaultReportMonthLabel',
        style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w800),
      ),
      const SizedBox(height: 8),
      const Text(
        'OCR/AI fills only readable values automatically. A dash (—) means the value was not visible in the image, never an AI guess. Review or edit before sending to the client.',
      ),
      const SizedBox(height: 12),
      _templateFieldFormSection(),
      Card(
        color: const Color(0xfff4f8ff),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Client Monthly Report',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  SizedBox(
                    width: 190,
                    child: TextFormField(
                      key: const ValueKey('cover_brand'),
                      initialValue:
                          coverEdits['CLIENT / BRAND'] ??
                          widget.business['name']?.toString() ??
                          'Client',
                      onChanged: (value) {
                        _updateReportFormValue(
                          coverEdits,
                          'CLIENT / BRAND',
                          value,
                        );
                      },
                      decoration: const InputDecoration(
                        labelText: 'CLIENT / BRAND',
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 170,
                    child: TextFormField(
                      key: const ValueKey('cover_month'),
                      initialValue:
                          coverEdits['REPORT MONTH'] ??
                          _defaultReportMonthLabel,
                      onChanged: (value) {
                        _updateReportFormValue(
                          coverEdits,
                          'REPORT MONTH',
                          value,
                        );
                      },
                      decoration: const InputDecoration(
                        labelText: 'REPORT MONTH',
                        hintText: 'Enter month',
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 210,
                    child: TextFormField(
                      key: const ValueKey('cover_date_range'),
                      initialValue: coverEdits['DATE RANGE'] ?? 'Overall',
                      onChanged: (value) {
                        _updateReportFormValue(coverEdits, 'DATE RANGE', value);
                      },
                      decoration: const InputDecoration(
                        labelText: 'DATE RANGE',
                        hintText: 'Enter date range',
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 190,
                    child: TextFormField(
                      key: const ValueKey('cover_prepared_by'),
                      initialValue: coverEdits['PREPARED BY'] ?? '',
                      onChanged: (value) {
                        _updateReportFormValue(
                          coverEdits,
                          'PREPARED BY',
                          value,
                        );
                      },
                      decoration: const InputDecoration(
                        labelText: 'PREPARED BY',
                        hintText: 'Employee name',
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 230,
                    child: TextFormField(
                      key: const ValueKey('cover_file_name'),
                      initialValue: coverEdits['FILE NAME'] ?? '',
                      onChanged: (value) {
                        _updateReportFormValue(coverEdits, 'FILE NAME', value);
                      },
                      decoration: const InputDecoration(
                        labelText: 'DOWNLOAD FILE NAME',
                        hintText: 'Optional custom name',
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ),
                ],
              ),
              _providersUsedStrip(),
            ],
          ),
        ),
      ),
      const SizedBox(height: 12),
      ...active.map((provider) {
        final dashboardSource =
            <String, String>{
              'Google Business Profile': 'Google Business Profile Dashboard',
              'Google Ads': 'Google Ads Dashboard',
              'YouTube': 'YouTube Dashboard',
              'Facebook': 'Facebook Dashboard',
              'Meta Ads': 'Meta Ads Dashboard',
              'Instagram': 'Instagram Dashboard',
              'LinkedIn': 'LinkedIn Dashboard',
              'LinkedIn Ads': 'LinkedIn Ads Dashboard',
              'Twitter / X': 'Twitter Dashboard',
              'Twitter / X Dashboard': 'Twitter Dashboard',
            }[provider] ??
            provider;
        final extracted = provider == 'Channel Summary'
            ? _channelSummaryValues()
            : (metrics[dashboardSource] ?? <String, String>{});
        final templateFields = _fieldsForPage(provider);
        final manualFieldsSection =
            _formSectionForPage(dashboardSource) ?? dashboardSource;
        final fieldNames = <String>{
          ...templateFields,
          ...?manualFields[provider],
          ...?manualFields[dashboardSource],
          ...?manualFields[manualFieldsSection],
        };
        if (provider == 'Next Month Plan') {
          const planProviderPrefixes = <String, String>{
            'Google Business Profile Dashboard': 'gmb_gbp_',
            'Google Ads Dashboard': 'google_ads_',
            'Meta Ads Dashboard': 'meta_ads_',
            'LinkedIn Ads Dashboard': 'linkedin_ads_',
            'Instagram Dashboard': 'instagram_',
            'Facebook Dashboard': 'facebook_',
            'YouTube Dashboard': 'youtube_',
            'LinkedIn Dashboard': 'linkedin_organic_',
            'Twitter Dashboard': 'twitter_x_',
            'Creatives Published': 'creatives_',
          };
          final enabledPrefixes = planProviderPrefixes.entries
              .where((entry) => uploads[entry.key]?.isNotEmpty ?? false)
              .map((entry) => entry.value)
              .toSet();
          // Approvals and remarks are shared plan notes; all other
          // rows are shown only for a provider that was selected.
          fieldNames.removeWhere(
            (field) =>
                field != 'approvals_inputs' &&
                field != 'remarks' &&
                !enabledPrefixes.any(field.startsWith),
          );
        }
        if (provider == 'Channel Summary') {
          const summaryProviderPrefixes = <String, String>{
            'Google Business Profile Dashboard': 'gmb_',
            'Google Ads Dashboard': 'google_ads_',
            'Meta Ads Dashboard': 'meta_ads_',
            'LinkedIn Ads Dashboard': 'linkedin_ads_',
            'Instagram Dashboard': 'instagram_',
            'Facebook Dashboard': 'facebook_',
            'YouTube Dashboard': 'youtube_',
            'LinkedIn Dashboard': 'linkedin_organic_',
            'Twitter Dashboard': 'twitter_x_',
          };
          final enabledPrefixes = summaryProviderPrefixes.entries
              .where((entry) => uploads[entry.key]?.isNotEmpty ?? false)
              .map((entry) => entry.value)
              .toSet();
          fieldNames.removeWhere(
            (field) => !enabledPrefixes.any(field.startsWith),
          );
        }
        const tableOnly = <String>{
          'campaign',
          'impr',
          'conv',
          'cpl',
          'campaign_ad_set',
          'campaign_group_campaign',
          'top_search_keyword',
          'searches',
          'optimization_done',
        };
        const comparisonPages = <String>{
          'Google Business Profile',
          'Google Ads',
          'YouTube',
          'Facebook',
          'Meta Ads',
          'Instagram',
          'LinkedIn',
          'LinkedIn Ads',
          'Twitter / X',
        };
        // Materialize before mutating fieldNames. Iterating lazily over
        // a Set while adding to it crashes Flutter web at render time.
        final comparisonFields = comparisonPages.contains(provider)
            ? fieldNames
                  .where(
                    (key) =>
                        !tableOnly.contains(key) &&
                        !key.endsWith('_vs_last_month'),
                  )
                  .map((key) => '${key}_vs_last_month')
                  .toList()
            : const <String>[];
        fieldNames.addAll(comparisonFields);
        final formValuesSection = provider == 'Channel Summary'
            ? 'Channel Summary'
            : dashboardSource;
        final formValues =
            metrics[formValuesSection] ?? const <String, String>{};
        final fields = <String, String>{
          for (final key in fieldNames.where(
            (key) => !(hiddenFields[provider]?.contains(key) ?? false),
          ))
            key: formValues[key] ?? extracted[key] ?? '',
        };
        return Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    if (providerForName(provider) != null) ...[
                      ProviderLogo.fromName(provider, size: 22),
                      const SizedBox(width: 8),
                    ],
                    Expanded(
                      child: Text(
                        provider,
                        style: const TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ],
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: Wrap(
                    children: [
                      if (provider == 'Next Month Plan')
                        TextButton.icon(
                          onPressed: _generatingNextMonthPlan
                              ? null
                              : _generateNextMonthPlan,
                          icon: _generatingNextMonthPlan
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.auto_awesome_outlined),
                          label: Text(
                            _generatingNextMonthPlan
                                ? 'Generating…'
                                : 'Generate suggestions',
                          ),
                        ),
                      TextButton.icon(
                        onPressed: () =>
                            _addManualField(provider, dashboardSource),
                        icon: const Icon(Icons.add_box_outlined),
                        label: const Text('Add field'),
                      ),
                      if ((hiddenFields[provider]?.isNotEmpty ?? false))
                        PopupMenuButton<String>(
                          tooltip: 'Add field',
                          icon: const Icon(Icons.add_box_outlined),
                          onSelected: (field) => setState(
                            () => hiddenFields[provider]!.remove(field),
                          ),
                          itemBuilder: (_) => hiddenFields[provider]!
                              .map(
                                (field) => PopupMenuItem(
                                  value: field,
                                  child: Text('Add ${_fieldLabel(field)}'),
                                ),
                              )
                              .toList(),
                        ),
                    ],
                  ),
                ),
                if ((notes[provider] ?? '').isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      notes[provider]!,
                      style: const TextStyle(color: Colors.black54),
                    ),
                  ),
                if (_isExpandableTablePage(provider))
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton.icon(
                      onPressed:
                          (visibleTableRows[provider] ?? 1) >=
                              _maximumRowsForPage(provider)
                          ? null
                          : () => setState(
                              () => visibleTableRows[provider] =
                                  (visibleTableRows[provider] ?? 1) + 1,
                            ),
                      icon: const Icon(Icons.add_circle_outline),
                      label: const Text('Add row'),
                    ),
                  ),
                const SizedBox(height: 12),
                if (!previewPageFields.containsKey(provider))
                  const Text(
                    'Image-only dashboard section: the uploaded dashboard image will be placed on this report page. No data entry is required here.',
                  ),
                if (provider == 'Creative Showcase') ...[
                  const SizedBox(height: 10),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton.icon(
                      onPressed: addCreativeShowcaseImages,
                      icon: const Icon(Icons.file_upload_outlined),
                      label: const Text('Bulk upload posters'),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    children: [
                      for (final slot in creativeShowcaseSlots)
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            OutlinedButton.icon(
                              onPressed: () => addCreativeShowcaseImage(slot),
                              icon: const Icon(
                                Icons.add_photo_alternate_outlined,
                              ),
                              label: Text(
                                creativeShowcaseUploads.containsKey(slot)
                                    ? 'Replace $slot'
                                    : 'Upload $slot',
                              ),
                            ),
                            if (creativeShowcaseUploads.containsKey(slot)) ...[
                              IconButton(
                                tooltip: 'View $slot',
                                onPressed: () => _viewScreenshot(
                                  creativeShowcaseUploads[slot]!,
                                ),
                                icon: const Icon(Icons.visibility_outlined),
                              ),
                              IconButton(
                                tooltip: 'Remove $slot',
                                onPressed: () =>
                                    _removeCreativeShowcaseImage(slot),
                                icon: const Icon(Icons.delete_outline),
                              ),
                            ],
                          ],
                        ),
                    ],
                  ),
                ],
                Wrap(
                  spacing: 12,
                  runSpacing: 0,
                  children: fields.entries
                      .map(
                        (item) => SizedBox(
                          width: _isExpandableTablePage(provider)
                              ? (MediaQuery.sizeOf(context).width - 112) / 3
                              : MediaQuery.sizeOf(context).width - 80,
                          child: Stack(
                            children: [
                              Padding(
                                padding: const EdgeInsets.only(bottom: 10),
                                child: item.key.startsWith('optimization_done_')
                                    ? DropdownButtonFormField<String>(
                                        key: ValueKey(
                                          'metric_form_${provider}_${item.key}',
                                        ),
                                        initialValue: item.value.isEmpty
                                            ? null
                                            : item.value,
                                        decoration: InputDecoration(
                                          labelText:
                                              'Optimization done — row ${item.key.split('_').last}',
                                          border: const OutlineInputBorder(),
                                        ),
                                        items:
                                            const [
                                                  'Completed',
                                                  'In progress',
                                                  'Not started',
                                                ]
                                                .map(
                                                  (value) => DropdownMenuItem(
                                                    value: value,
                                                    child: Text(value),
                                                  ),
                                                )
                                                .toList(),
                                        onChanged: (value) {
                                          final values = metrics.putIfAbsent(
                                            formValuesSection,
                                            () => <String, String>{},
                                          );
                                          _updateReportFormValue(
                                            values,
                                            item.key,
                                            value ?? '',
                                          );
                                        },
                                      )
                                    : TextFormField(
                                        key: ValueKey(
                                          'metric_form_${provider}_${item.key}',
                                        ),
                                        initialValue: item.value,
                                        minLines:
                                            item.key == 'insights_next_actions'
                                            ? 5
                                            : 1,
                                        maxLines:
                                            item.key == 'insights_next_actions'
                                            ? 8
                                            : 1,
                                        onChanged: (value) {
                                          final values = metrics.putIfAbsent(
                                            formValuesSection,
                                            () => <String, String>{},
                                          );
                                          _updateReportFormValue(
                                            values,
                                            item.key,
                                            value,
                                          );
                                        },
                                        decoration: InputDecoration(
                                          labelText:
                                              item.key ==
                                                  'insights_next_actions'
                                              ? 'Insights & next actions'
                                              : (item.key.endsWith(
                                                      '_vs_last_month',
                                                    )
                                                    ? '${_fieldLabel(item.key.substring(0, item.key.length - 14))} (vs last month)'
                                                    : _fieldLabel(item.key)),
                                          border: const OutlineInputBorder(),
                                        ),
                                      ),
                              ),
                              Positioned(
                                top: 0,
                                right: 0,
                                child: IconButton(
                                  icon: const Icon(
                                    Icons.delete_outline,
                                    size: 18,
                                  ),
                                  tooltip: 'Remove field',
                                  onPressed: () async {
                                    final remove = await showDialog<bool>(
                                      context: context,
                                      builder: (dialogContext) => AlertDialog(
                                        title: const Text('Remove field?'),
                                        content: Text(
                                          'Remove ${_fieldLabel(item.key)} from Preview/Edit and the exported report?',
                                        ),
                                        actions: [
                                          TextButton(
                                            onPressed: () => Navigator.pop(
                                              dialogContext,
                                              false,
                                            ),
                                            child: const Text('Cancel'),
                                          ),
                                          FilledButton(
                                            onPressed: () => Navigator.pop(
                                              dialogContext,
                                              true,
                                            ),
                                            child: const Text('Remove'),
                                          ),
                                        ],
                                      ),
                                    );
                                    if (remove != true || !mounted) return;
                                    setState(() {
                                      hiddenFields
                                          .putIfAbsent(
                                            provider,
                                            () => <String>{},
                                          )
                                          .add(item.key);
                                      metrics.putIfAbsent(
                                        formValuesSection,
                                        () => <String, String>{},
                                      )[item.key] = '';
                                    });
                                  },
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                      .toList(),
                ),
              ],
            ),
          ),
        );
      }),
      Wrap(
        alignment: WrapAlignment.end,
        spacing: 12,
        runSpacing: 10,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          OutlinedButton(
            onPressed: () {
              setState(() => review = false);
              _scheduleDraftSave();
            },
            child: const Text('Back to dashboards'),
          ),
          OutlinedButton.icon(
            onPressed: previewReport,
            style: OutlinedButton.styleFrom(
              foregroundColor: const Color(0xFF0757D5),
              side: const BorderSide(color: Color(0xFFBFD6F7)),
            ),
            icon: const Icon(Icons.visibility_outlined, size: 18),
            label: const Text('Preview'),
          ),
          FilledButton.icon(
            onPressed: _passingReport ? null : passReport,
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFF16A34A),
            ),
            icon: _passingReport
                ? const SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Icon(Icons.send_rounded, size: 18),
            label: Text(_passingReport ? 'Submitting…' : 'Pass report'),
          ),
          FilledButton(
            onPressed: null,
            child: const Text('Download after approval'),
          ),
        ],
      ),
    ],
  );
}

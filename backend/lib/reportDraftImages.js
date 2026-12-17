'use strict';

// Report editor images used to be saved as one large base64 JSON document.
// Several ordinary dashboards plus posters can exceed MariaDB's packet size.
// Store each image separately and keep report_data as compact JSON instead.
const IMAGE_CHUNK_BYTES = 512 * 1024;

function imageList(value) {
  return Array.isArray(value) ? value.filter((item) => item && typeof item === 'object') : [];
}

function extractEmbeddedReportImages(reportData) {
  const source = reportData && typeof reportData === 'object' ? reportData : {};
  const hasImageCollection = Array.isArray(source.allScreenshots) || Array.isArray(source.screenshots);
  const primary = imageList(source.allScreenshots).some((item) => String(item.bytesBase64 || '').length > 0)
    ? imageList(source.allScreenshots)
    : imageList(source.screenshots);
  const images = [];
  const seen = new Set();
  for (const raw of primary) {
    const encoded = String(raw.bytesBase64 || '').replace(/^data:[^,]+,/, '');
    if (!encoded) continue;
    let bytes;
    try {
      bytes = Buffer.from(encoded, 'base64');
    } catch (_) {
      continue;
    }
    if (!bytes.length) continue;
    const key = `${raw.provider || ''}|${raw.slot || ''}|${raw.originalFilename || ''}|${bytes.length}|${encoded.slice(0, 64)}`;
    if (seen.has(key)) continue;
    seen.add(key);
    images.push({
      bytes,
      provider: String(raw.provider || 'NEEDS_PROVIDER').slice(0, 100),
      filename: String(raw.originalFilename || 'report_image').slice(0, 500),
      mimeType: String(raw.mimeType || 'image/jpeg').slice(0, 100),
      slot: raw.slot == null ? null : String(raw.slot).slice(0, 100),
      creativeProvider: raw.creativeProvider == null ? null : String(raw.creativeProvider).slice(0, 100),
    });
  }
  const strip = (values) => imageList(values).map((raw) => {
    const image = { ...raw };
    delete image.bytesBase64;
    return image;
  });
  return {
    hasImageCollection,
    images,
    reportData: {
      ...source,
      ...(Array.isArray(source.allScreenshots) ? { allScreenshots: strip(source.allScreenshots) } : {}),
      ...(Array.isArray(source.screenshots) ? { screenshots: strip(source.screenshots) } : {}),
    },
  };
}

async function replaceStoredDraftImages(connection, draftId, images) {
  await connection.query(
    "DELETE FROM report_workflow_screenshots WHERE draft_id = ? AND source_type = 'draft_payload'",
    [draftId],
  );
  for (const image of images) {
    const metadata = JSON.stringify({
      slot: image.slot,
      creativeProvider: image.creativeProvider,
    });
    const [insert] = await connection.query(
      `INSERT INTO report_workflow_screenshots
        (draft_id, original_filename, mime_type, image_data, provider_name,
         report_slot, image_metadata, source_type, ocr_status)
       VALUES (?, ?, ?, ?, ?, ?, ?, 'draft_payload', 'completed')`,
      [draftId, image.filename, image.mimeType, image.bytes.subarray(0, IMAGE_CHUNK_BYTES), image.provider,
        image.slot, metadata],
    );
    // Each SQL command remains safely below a stock MariaDB packet limit,
    // while LONGBLOB keeps the product free of an artificial image-size cap.
    for (let offset = IMAGE_CHUNK_BYTES; offset < image.bytes.length; offset += IMAGE_CHUNK_BYTES) {
      await connection.query(
        'UPDATE report_workflow_screenshots SET image_data = CONCAT(image_data, ?) WHERE id = ? AND draft_id = ?',
        [image.bytes.subarray(offset, offset + IMAGE_CHUNK_BYTES), insert.insertId, draftId],
      );
    }
  }
}

async function appendStoredDraftImage(connection, draftId, image) {
  if (image.slot) {
    await connection.query(
      "DELETE FROM report_workflow_screenshots WHERE draft_id = ? AND source_type = 'draft_payload' AND provider_name = ? AND report_slot = ?",
      [draftId, image.provider, image.slot],
    );
  }
  const metadata = JSON.stringify({
    slot: image.slot || null,
    creativeProvider: image.creativeProvider || null,
  });
  const [insert] = await connection.query(
    `INSERT INTO report_workflow_screenshots
      (draft_id, original_filename, mime_type, image_data, provider_name,
       report_slot, image_metadata, source_type, ocr_status)
     VALUES (?, ?, ?, ?, ?, ?, ?, 'draft_payload', 'completed')`,
    [draftId, image.filename, image.mimeType, image.bytes.subarray(0, IMAGE_CHUNK_BYTES), image.provider,
      image.slot || null, metadata],
  );
  for (let offset = IMAGE_CHUNK_BYTES; offset < image.bytes.length; offset += IMAGE_CHUNK_BYTES) {
    await connection.query(
      'UPDATE report_workflow_screenshots SET image_data = CONCAT(image_data, ?) WHERE id = ? AND draft_id = ?',
      [image.bytes.subarray(offset, offset + IMAGE_CHUNK_BYTES), insert.insertId, draftId],
    );
  }
  return Number(insert.insertId);
}

function screenshotMetadata(row) {
  let extra = {};
  try {
    extra = JSON.parse(row.image_metadata || '{}');
  } catch (_) {}
  return {
    provider: row.provider_name || 'NEEDS_PROVIDER',
    slot: extra.slot || row.report_slot || undefined,
    creativeProvider: extra.creativeProvider || undefined,
    bytesBase64: Buffer.from(row.image_data || []).toString('base64'),
    mimeType: row.mime_type || 'image/jpeg',
    originalFilename: row.original_filename || 'saved_report_image',
  };
}

async function hydrateStoredDraftImages(executor, draftId, reportData) {
  const [rows] = await executor.query(
    `SELECT original_filename, mime_type, image_data, provider_name, report_slot, image_metadata
     FROM report_workflow_screenshots
     WHERE draft_id = ? ORDER BY created_at, id`,
    [draftId],
  );
  if (!rows.length) return reportData;
  // The asset table is the durable source. Retain any legacy inline image
  // that is not yet represented there, rather than hiding it merely because
  // this draft also has newer, separately stored assets.
  const stored = rows.map(screenshotMetadata);
  const inline = imageList(reportData?.allScreenshots).some((item) => String(item.bytesBase64 || '').length > 0)
    ? imageList(reportData?.allScreenshots)
    : imageList(reportData?.screenshots);
  const images = [...stored];
  const seen = new Set(stored.map((image) => [
    String(image.provider || ''),
    String(image.slot || ''),
    String(image.originalFilename || ''),
  ].join('|')));
  for (const image of inline) {
    if (!String(image.bytesBase64 || '').length) continue;
    const key = [
      String(image.provider || ''),
      String(image.slot || ''),
      String(image.originalFilename || ''),
    ].join('|');
    if (seen.has(key)) continue;
    seen.add(key);
    images.push({ ...image });
  }
  return {
    ...reportData,
    // Lets the editor avoid re-posting the same binaries on an ordinary
    // autosave after this durable source has restored them.
    _storedDraftImages: true,
    allScreenshots: images,
    screenshots: images.map((image) => ({ ...image })),
  };
}

module.exports = {
  extractEmbeddedReportImages,
  appendStoredDraftImage,
  replaceStoredDraftImages,
  hydrateStoredDraftImages,
  screenshotMetadata,
};

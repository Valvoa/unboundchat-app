# SPDX-License-Identifier: MIT
"""Strict opt-in original vision seed authorization and trusted image metadata."""
import base64
import hashlib
from pathlib import Path
import re
from workspace_namespace import WorkspaceNamespace

MAX_SEED_BYTES = 8 * 1024 * 1024
PNG_MAGIC = b'\x89PNG\r\n\x1a\n'


def supports_vision(profile):
    if profile is None:
        return False
    from original_compression_seam import declared_profile
    declared_profile(profile)
    return profile['supports_vision']


def validate_seeded_images(images, enabled):
    if not isinstance(images, list) or len(images) > 8:
        raise ValueError('Invalid original seeded images')
    if images and not enabled:
        raise ValueError('Original image capability not enabled')
    paths = set()
    for image in images:
        if not isinstance(image, dict) or set(image) != {'path', 'virtual_path', 'sha256', 'mime_type', 'bytes'}:
            raise ValueError('Invalid original image descriptor')
        if not isinstance(image['path'], str) or not image['path'].startswith('/') or image['path'] in paths:
            raise ValueError('Invalid original image path')
        if not isinstance(image['virtual_path'], str) or not image['virtual_path'].startswith('/chat/'):
            raise ValueError('Invalid original virtual image path')
        for value in (image['path'], image['virtual_path']):
            if '\\' in value or any(part in {'', '.', '..'} for part in value[1:].split('/')):
                raise ValueError('Noncanonical original image descriptor path')
        if not isinstance(image['sha256'], str) or not re.fullmatch('[0-9a-f]{64}', image['sha256']):
            raise ValueError('Invalid original image SHA')
        if image['mime_type'] != 'image/png' or type(image['bytes']) is not int or not 0 < image['bytes'] <= MAX_SEED_BYTES:
            raise ValueError('Invalid original image representation')
        paths.add(image['path'])
    return images



def validate_task(task, resolved_seed_bytes):
    """Build virtual descriptors from sealed seed bytes, never model claims."""
    enabled = supports_vision(task.get('model_profile'))
    requirements = task.get('oracles', {}).get('required_model_images')
    if requirements is None:
        return []
    if not isinstance(requirements, list) or not 1 <= len(requirements) <= 8 or not enabled:
        raise ValueError('Invalid required original model images')
    descriptors, seen = [], set()
    for row in requirements:
        if not isinstance(row, dict) or set(row) != {'path', 'sha256', 'mime_type', 'required_tool'}:
            raise ValueError('Invalid required original image contract')
        path = row['path']
        if not isinstance(path, str) or not path.startswith('/chat/') or '\\' in path or any(part in {'', '.', '..'} for part in path[1:].split('/')) or path in seen:
            raise ValueError('Invalid required original image path')
        if row['required_tool'] != 'vision_analyze':
            raise ValueError('Unsupported required original image tool')
        seeds = [seed for seed in task.get('seed_files', []) if seed.get('path') == path]
        data = resolved_seed_bytes.get(path)
        if len(seeds) != 1 or not isinstance(data, bytes) or not data.startswith(PNG_MAGIC):
            raise ValueError('Required original image is not a complete PNG seed')
        if seeds[0].get('mime_type') != row['mime_type'] or seeds[0].get('sha256') != row['sha256'] or hashlib.sha256(data).hexdigest() != row['sha256']:
            raise ValueError('Required original image seed binding mismatch')
        descriptor = dict(path=path, virtual_path=path, sha256=row['sha256'], mime_type=row['mime_type'], bytes=len(data))
        validate_seeded_images([descriptor], enabled)
        descriptors.append(descriptor)
        seen.add(path)
    return descriptors


def authorize_image(arguments, workspace, images, enabled, *, workspace_namespace=None):
    validate_seeded_images(images, enabled)
    if not enabled:
        raise ValueError('Original vision disabled')
    if not isinstance(arguments, dict) or arguments.get('region') is not None:
        raise ValueError('Original image crop not qualified')
    path = arguments.get('image_url')
    if not isinstance(path, str) or '://' in path or path.startswith('data:'):
        raise ValueError('Original image must be a declared workspace seed')
    descriptor = next((image for image in images if image['path'] == path), None)
    if descriptor is None:
        raise ValueError('Original image is not explicitly seeded')
    if Path(workspace).is_symlink():
        raise ValueError('Original image workspace symlink denied')
    namespace = WorkspaceNamespace(workspace, workspace_namespace)
    target = namespace.resolve(path)
    if not target.is_relative_to(namespace.workspace):
        raise ValueError('Original image escapes workspace')
    current = namespace.workspace
    if current.is_symlink():
        raise ValueError('Original image workspace symlink denied')
    for part in target.relative_to(namespace.workspace).parts:
        current /= part
        if current.is_symlink():
            raise ValueError('Original image symlink denied')
    # Resolve also rejects symlinks in virtual_chat_v2. For legacy absolute paths
    # inspect the lexical components before resolution so a symlink back inside
    # the workspace cannot hide behind the canonical target.
    lexical = Path(path) if not path.startswith('/chat/') else namespace.workspace / path.removeprefix('/chat/')
    if not lexical.is_relative_to(namespace.workspace):
        raise ValueError('Original image lexical scope denied')
    current = namespace.workspace
    for part in lexical.relative_to(namespace.workspace).parts:
        if part in {'', '.', '..'}:
            raise ValueError('Original image noncanonical path')
        current /= part
        if current.is_symlink():
            raise ValueError('Original image symlink denied')
    if not target.is_file() or target.stat().st_size != descriptor['bytes']:
        raise ValueError('Original image source size mismatch')
    data = target.read_bytes()
    if not data.startswith(PNG_MAGIC) or hashlib.sha256(data).hexdigest() != descriptor['sha256']:
        raise ValueError('Original image source SHA mismatch')
    return descriptor


def decoded_image(part):
    if isinstance(part, dict) and part.get('type') == 'input_image':
        raise ValueError('Original input_image transport not qualified')
    if not isinstance(part, dict) or part.get('type') != 'image_url':
        return None
    value = part.get('image_url')
    if not isinstance(value, dict) or set(value) - {'url', 'detail'} or not isinstance(value.get('url'), str):
        raise ValueError('Invalid original image part')
    prefix, separator, encoded = value['url'].partition(',')
    if prefix != 'data:image/png;base64' or not separator or len(encoded) > ((MAX_SEED_BYTES + 2) // 3) * 4:
        raise ValueError('Original image transport unsupported')
    data = base64.b64decode(encoded, validate=True)
    if not data.startswith(PNG_MAGIC) or not 0 < len(data) <= MAX_SEED_BYTES:
        raise ValueError('Invalid original PNG transport')
    return dict(sha256=hashlib.sha256(data).hexdigest(), mime_type='image/png', bytes=len(data))


def tool_image_receipt(result, descriptor, tool_call_id, sequence):
    if not isinstance(result, dict) or result.get('_multimodal') is not True or result.get('meta', {}).get('native_vision') is not True:
        raise ValueError('Original vision did not produce native image')
    images = [decoded_image(part) for part in result.get('content', [])]
    images = [image for image in images if image is not None]
    if len(images) != 1 or any(images[0][key] != descriptor[key] for key in ('sha256', 'mime_type', 'bytes')):
        raise ValueError('Original native image source mismatch')
    return dict(**images[0], path=descriptor['path'], virtual_path=descriptor['virtual_path'],
        source_sha256=descriptor['sha256'], tool_call_id=tool_call_id,
        tool_name='vision_analyze', sequence=sequence, native_vision=True)


def main_image_receipts(messages, enabled, images, sequence, *, trusted_calls=None):
    # Native chat-completions serialization intentionally strips TOOL name.
    # Require the independently observed worker identity and seeded byte proof.
    from original_image_wire_binding import bind
    return bind(messages, enabled=enabled, seeded_images=images,
                trusted_calls=[] if trusted_calls is None else trusted_calls,
                sequence=sequence)

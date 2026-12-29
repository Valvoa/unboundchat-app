-- SPDX-License-Identifier: MIT
INSERT INTO folders (id, name) VALUES (901, 'Synthetic retained folder');
INSERT INTO conversations (id, title, folder_id) VALUES (901, 'Synthetic retained chat', 901);
INSERT INTO messages (id, conversation_id, content, role, status) VALUES (901, 901, 'Synthetic retained content', 'user', 'sent');
INSERT INTO attachments (id, message_id, file_path, file_name, type, file_size) VALUES (901, 901, '/synthetic/legacy/file.txt', 'file.txt', 'document', 7);

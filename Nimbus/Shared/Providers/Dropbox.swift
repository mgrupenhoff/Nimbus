/// Its service documents are Dropbox Paper's. They can't be tested directly;
/// this follows rclone's dropbox backend.
struct Dropbox: CloudProvider {
    let holdsServiceDocuments = true
}

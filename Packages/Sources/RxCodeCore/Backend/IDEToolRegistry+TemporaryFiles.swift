import Foundation

extension IDEToolRegistry {
    public static let listThreadTempFiles = IDETool(
        name: "ide__list_thread_temp_files",
        description: "List this thread's temporary workspaces and possible older /tmp items referenced by its commands, with IDs and allocated bytes. Older items may be shared.",
        visibility: .alwaysIDEOnly,
        inputSchema: .object([
            "type": .string("object"), "properties": .object([:]), "additionalProperties": .bool(false)
        ])
    )

    public static let cleanThreadTempFiles = IDETool(
        name: "ide__clean_thread_temp_files",
        description: "Request to move selected temporary items from this thread to Trash. Pass IDs from ide__list_thread_temp_files only after work using them has stopped. RxCode asks the user for confirmation. Never retry a cancellation unless asked.",
        visibility: .alwaysIDEOnly,
        inputSchema: .object([
            "type": .string("object"),
            "properties": .object([
                "ids": .object([
                    "type": .string("array"), "items": .object(["type": .string("string")]),
                    "minItems": .number(1), "maxItems": .number(10), "uniqueItems": .bool(true)
                ])
            ]),
            "required": .array([.string("ids")]), "additionalProperties": .bool(false)
        ])
    )
}

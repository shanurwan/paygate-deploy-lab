package store

import (
	"context"
	"errors"
	"strconv"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
)

// Dynamo stores records in a DynamoDB table with partition key "key" and a
// TTL attribute "expires_at". Begin is a conditional put, so two replicas
// racing on the same key cannot both start the payment.
type Dynamo struct {
	Client *dynamodb.Client
	Table  string
	TTL    time.Duration
}

func (d *Dynamo) Begin(ctx context.Context, r Record) (Record, bool, error) {
	_, err := d.Client.PutItem(ctx, &dynamodb.PutItemInput{
		TableName: aws.String(d.Table),
		Item: map[string]types.AttributeValue{
			"key":        &types.AttributeValueMemberS{Value: r.Key},
			"purchase":   &types.AttributeValueMemberS{Value: r.Purchase},
			"amount":     &types.AttributeValueMemberN{Value: strconv.FormatInt(r.Amount, 10)},
			"status":     &types.AttributeValueMemberS{Value: r.Status},
			"created":    &types.AttributeValueMemberN{Value: strconv.FormatInt(r.Created.UnixMilli(), 10)},
			"expires_at": &types.AttributeValueMemberN{Value: strconv.FormatInt(r.Created.Add(d.TTL).Unix(), 10)},
		},
		ConditionExpression:      aws.String("attribute_not_exists(#k)"),
		ExpressionAttributeNames: map[string]string{"#k": "key"},
	})
	if err == nil {
		return r, true, nil
	}
	var cf *types.ConditionalCheckFailedException
	if !errors.As(err, &cf) {
		return Record{}, false, err
	}
	old, err := d.Get(ctx, r.Key)
	return old, false, err
}

func (d *Dynamo) Complete(ctx context.Context, key, status, auth string) error {
	_, err := d.Client.UpdateItem(ctx, &dynamodb.UpdateItemInput{
		TableName:                aws.String(d.Table),
		Key:                      map[string]types.AttributeValue{"key": &types.AttributeValueMemberS{Value: key}},
		UpdateExpression:         aws.String("SET #s = :s, auth_code = :a"),
		ExpressionAttributeNames: map[string]string{"#s": "status"},
		ExpressionAttributeValues: map[string]types.AttributeValue{
			":s": &types.AttributeValueMemberS{Value: status},
			":a": &types.AttributeValueMemberS{Value: auth},
		},
	})
	return err
}

func (d *Dynamo) Get(ctx context.Context, key string) (Record, error) {
	out, err := d.Client.GetItem(ctx, &dynamodb.GetItemInput{
		TableName:      aws.String(d.Table),
		Key:            map[string]types.AttributeValue{"key": &types.AttributeValueMemberS{Value: key}},
		ConsistentRead: aws.Bool(true),
	})
	if err != nil {
		return Record{}, err
	}
	if out.Item == nil {
		return Record{}, ErrNotFound
	}
	r := Record{Key: key}
	if v, ok := out.Item["purchase"].(*types.AttributeValueMemberS); ok {
		r.Purchase = v.Value
	}
	if v, ok := out.Item["status"].(*types.AttributeValueMemberS); ok {
		r.Status = v.Value
	}
	if v, ok := out.Item["auth_code"].(*types.AttributeValueMemberS); ok {
		r.AuthCode = v.Value
	}
	if v, ok := out.Item["amount"].(*types.AttributeValueMemberN); ok {
		r.Amount, _ = strconv.ParseInt(v.Value, 10, 64)
	}
	if v, ok := out.Item["created"].(*types.AttributeValueMemberN); ok {
		ms, _ := strconv.ParseInt(v.Value, 10, 64)
		r.Created = time.UnixMilli(ms)
	}
	return r, nil
}
